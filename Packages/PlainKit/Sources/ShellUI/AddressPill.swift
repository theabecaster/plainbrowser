#if canImport(UIKit)
import BrowserCore
import CoreText
import DesignSystem
import os
import PerfSignposts
import UIKit

/// The pill's fixed words, looked up once: the pill lays itself out and updates while a page loads
/// and scrolls. A change of language relaunches the app.
private enum PillWords {
    static let placeholder = String(localized: "Search or enter address")
    static let askBrowseForMe = String(localized: "Ask Browse for Me")
    static let newTab = String(localized: "New Tab")
    static let address = String(localized: "Address")
    static let addressHint = String(localized: "Search or enter an address. Long press for page actions.")
    static let privateAddress = String(localized: "Private Address")
}

/// The URL pill: a paper-tinted glass capsule at the bottom (Brand/identity.md, URL bar).
///
/// Resting, it shows the page's host and the load progress; a tap opens the search and a long
/// press the page sheet. Editing, it is the search field, with the mint-to-blue focus rim.
/// The same view does both, so focusing is the bar growing, not a second view appearing.
///
/// Collapsed (`isCompact`), it takes taps and the push off its edge (`TabSwipe`) only: it sits in the
/// home-indicator zone, where the other swipes and holds belong to the system.
///
/// At its leading edge, while Dark Pages is applied to the page (or the user turned it off on
/// this site), a small indicator toggles it for the site (docs/state-rules.md, section 3).
final class AddressPill: UIView {
    let textField: UITextField = AddressField()
    /// Escape on a hardware keyboard, while the field has the keyboard.
    var onEscape: () -> Void {
        get { (textField as? AddressField)?.onEscape ?? {} }
        set { (textField as? AddressField)?.onEscape = newValue }
    }
    let progressBar = ProgressBar.pageLoad()
    private let glass = Glass.makeView(shape: .capsule, interactive: true)
    /// The soft paper glow under the glass, so the host reads over any page.
    private let scrim = ChromeScrim(
        feather: FixedChoices.chromeGlowFeather, inset: FixedChoices.chromeGlowInset, opacity: FixedChoices.chromeGlowOpacity
    )
    private let hostLabel = HostLabel()
    /// On the glass while it takes the new mode's tint (`coverWithMode`).
    private weak var fieldCover: UIView?
    private let rim = FocusRim()
    /// Where the last tap landed, as a share of the width, until the field it opens takes it.
    private var touched: CGFloat?

    /// A tap on the resting pill.
    var onTap: () -> Void = {}
    /// A long press on the resting pill: the page sheet.
    var onLongPress: () -> Void = {}
    /// Copy inside the field, while it shows the page's own address untouched.
    var onCopy: () -> Void = {}
    private var copyToken = 0

    /// What sits at the field's trailing end (docs/research/arc-address-expand.md): Arc Search's
    /// field shows a microphone and a second option while empty, and a clear button once typed in.
    enum Accessory: Equatable {
        case none
        /// Copy, while the field shows the page's own address untouched.
        case copy
        /// Dictation, and Browse for Me (armed: Return browses). Both keep their places while
        /// dictation listens: the microphone turns to its listening look, and a tap stops it.
        case options(mic: Microphone?, browse: Bool, armed: Bool)
        /// Clear, while there is typed text.
        case clear
    }

    enum Microphone { case resting, listening }

    private(set) var accessory = Accessory.none
    /// The microphone in the field: start dictation, or stop it.
    var onMic: () -> Void = {}
    /// Browse for Me in the empty field: arm it, or disarm it.
    var onBrowse: () -> Void = {}
    /// The field's one trailing view (`FieldOptions`), there from the start.
    private(set) lazy var fieldOptions: FieldOptions = {
        FieldOptions { [weak self] option, button in
            guard let self else { return }
            switch option {
            case .copy: name(button, "field.copy", String(localized: "Copy Link")) { [weak self] in self?.copyTapped() }
            case .mic: name(button, "field.mic", String(localized: "Dictate")) { [weak self] in self?.onMic() }
            case .browse: name(button, "field.browse", String(localized: "Browse for Me")) { [weak self] in self?.onBrowse() }
            case .clear: name(button, "field.clear", String(localized: "Clear text")) { [weak self] in self?.clearTapped() }
            }
        }
    }()

    private func name(_ button: FieldOptionButton, _ identifier: String, _ label: String, action: @escaping () -> Void) {
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        LargeContent.show(button, title: label, image: UIImage(systemName: button.face.symbol))
        relabel(button, label)
    }

    private func relabel(_ button: FieldOptionButton, _ label: String) {
        button.accessibilityLabel = label
        LargeContent.set(button, title: label, image: UIImage(systemName: button.face.symbol))
    }

    /// The page appearance control: the glyph of what the page shows (a moon for Dark, a sun for
    /// Light, a slashed circle for Off), in the accent while Plain changes the page and in the ink
    /// for Off. A tap opens its menu (Dark, Light, Off), set by the shell with each state.
    private lazy var darkPagesButton: UIButton = {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        configuration.contentInsets = .zero
        let button = MenuReportingButton(configuration: configuration)
        button.maximumContentSizeCategory = .extraExtraExtraLarge
        button.translatesAutoresizingMaskIntoConstraints = false
        button.accessibilityIdentifier = "pill.pageAppearance"
        button.accessibilityLabel = String(localized: "Page Appearance")
        // The glyph changes with the page (`setPageAppearance`), which sets the viewer's image.
        LargeContent.show(button, title: String(localized: "Page Appearance"), image: nil)
        button.showsMenuAsPrimaryAction = true
        // Dark, Light, Off in that order wherever the menu opens (above the pill it would flip).
        button.preferredMenuElementOrder = .fixed
        button.alpha = 0
        button.isHidden = true
        return button
    }()
    /// What the control shows (`setPageAppearance`).
    private(set) var darkPagesIndicator = PageAppearanceIndicator.hidden
    /// The host gives way to the leading glyphs (Messages, Site Comments, Page Appearance): its
    /// leading edge stays past the last one placed (`updateLeadingGlyphs`).
    private var hostClearsGlyphs: NSLayoutConstraint!
    /// The indicator's place: after the Messages and Site Comments glyphs placed before it, toward
    /// the host (they stack side by side, owner 2026-12-07).
    private var darkPagesLeading: NSLayoutConstraint!
    /// The resting pill for VoiceOver while the indicator is its own element beside it.
    private lazy var addressElement = PillAccessibilityElement(pill: self)

    /// Reload at the resting pill's trailing end (`ControlRules.pillReload`), Stop (×) while the
    /// page loads; its long press offers Reload Without Cache (docs/decisions.md, "Reload in the
    /// pill"). Made the first time a page shows, so the start screen's launch builds nothing.
    var onReload: () -> Void = {}
    var onStop: () -> Void = {}
    var onReloadFromOrigin: () -> Void = {}
    private(set) var reloadFace = PillReloadFace.hidden
    private var reloadButton: UIButton?
    /// The glyph is new as the field closes, or came while the sheet still scales the pill: it fades
    /// in once that ends.
    private var reloadWaits = false
    /// The bar's collapse fades the glyph (`setCollapse`): 1 at rest, 0 once it is gone.
    private var reloadFade: CGFloat = 1
    /// The host's ends: 16 pt in, and at the trailing end Reload's room while it shows.
    private var hostLeading: NSLayoutConstraint!
    private var hostTrailing: NSLayoutConstraint!

    private(set) var isEditing = false
    /// Laid out open but not drawn there yet: a new tab's start screen is made first.
    var isStillToOpen: () -> Bool = { false }
    /// The bar is collapsed, or on its way there: only the tap works (and the indicator hides).
    var isCompact = false {
        didSet {
            guard isCompact != oldValue else { return }
            // Back at rest, Reload decides again by the resting width.
            if !isCompact { updateReloadYield(animated: true) }
            updateLeadingGlyphs(animated: true)
        }
    }
    /// A bar swipe between tabs is moving the hosts: the indicator belongs to the page leaving.
    private var isSlidingHost = false
    /// The resting pill's identifier, and the group's while the indicator and the stand-in show.
    static let identifier = "addressPill"
    static let groupIdentifier = "addressPillGroup"
    private var url: URL?
    private var notSecure = false
    /// What the pill can say for one form of the host (`HostTexts`): the whole host
    /// ("developer.apple.com", its subdomain dimmed), and the site alone ("apple.com") when the
    /// host has a subdomain. `usesSiteAlone` picks between them by the room (`chooseHostForm`).
    private var wholeHostTexts = HostTexts()
    private var siteTexts: HostTexts?
    private var usesSiteAlone = false
    private var texts: HostTexts { usesSiteAlone ? siteTexts ?? wholeHostTexts : wholeHostTexts }
    /// The page's host, split into its site and what stands before it (`HostDisplay`); nil for a
    /// search, a page without a host and the placeholder.
    private var hostParts: HostParts?
    /// The host the pill shows is exactly the site (the registrable domain): everything else
    /// gives way before it is cut (`fitPrivateHost`, `shortestKept`).
    private var showsSiteExactly: Bool {
        guard let parts = hostParts, parts.isRegistrable else { return false }
        return usesSiteAlone || parts.subdomain.isEmpty
    }
    /// The last form chosen: for which text, room and font (`chooseHostForm`).
    private var formChoice: (text: NSAttributedString, room: CGFloat, font: UIFont?)?
    /// What the resting pill says, and its short form for a pill too narrow for it.
    private var restingText: NSAttributedString? { texts.resting }
    private var compactText: NSAttributedString? { texts.compact }
    /// A private page's text without the private mark, for the phone bar's narrow pill: see
    /// `fitPrivateHost`.
    private var privateUnmarked: NSAttributedString? { texts.privateUnmarked }
    /// A private page that is not secure: its short form ("⚠ host") without the private mark,
    /// for the same fit (`fitPrivateHost`).
    private var privateCompactUnmarked: NSAttributedString? { texts.privateCompactUnmarked }
    /// A private page that is not secure: the host alone, the last the narrow pill falls back to
    /// (`fitPrivateHost`). Nil otherwise.
    private var privateHostOnly: NSAttributedString? { texts.privateHostOnly }
    /// The private page's lead word is Not Secure (not Reader or Translated, whose symbols stay).
    private var privateLeadIsNotSecure: Bool { lead == .notSecure && privateHostOnly != nil }
    /// The least of the text the phone bar's narrow pill keeps beside the Page Appearance glyph:
    /// the site whole ("apple.com": a registrable domain is never cut while a glyph can give way),
    /// or, for a host with no known site (an IP address, localhost), the host cut at its head down
    /// to its last `FixedChoices.privatePillKeepsHostCharacters` characters; with a private
    /// page's mark and a lead's symbol. The glyphs yield only when not even that fits
    /// (`appearanceShouldYield`, `leadingYields`).
    private var shortestKept: NSAttributedString?
    /// `shortestKept` never cut: the shortest text that still shows the site's name whole (the
    /// site alone, a lead word as its symbol, a private page's mark without the word). Reload and
    /// Stop give their room when not even this fits beside them (`nameFitsBesideReload`).
    private var shortestWhole: NSAttributedString?
    /// The pill sits between the phone bar's capsules (`BrowserViewController.usesSingleRow`),
    /// where a long host may not fit: the Page Appearance glyph gives the host its room
    /// (`appearanceYields`) and a private page keeps its site in sight (`fitPrivateHost`). So does
    /// the pill between the pairs of the Duo's inner screen (`arrangeTopBar`). Off for the others,
    /// which keep their own rules.
    var fitsNarrowRow = false {
        didSet {
            guard fitsNarrowRow != oldValue else { return }
            if !fitsNarrowRow, privateUnmarked != nil, let text = restingText {
                // Back to the whole text, cut in the middle as a private pill's always was.
                hostLabel.attributedText = text
            }
            setNeedsLayout()
        }
    }
    /// Between the pairs of the Duo's inner screen the placeholder draws a little smaller where the
    /// private mark or a longer language leaves it short of room: it read "Search or enter add…"
    /// upright. Whole at its own size it is as it was.
    var shrinksPlaceholder = false {
        didSet { if shrinksPlaceholder != oldValue { setNeedsLayout() } }
    }
    /// In a top bar a private page keeps its Not Secure symbol however narrow the pill: the small
    /// capsule draws the pill's text (`hostDrawing`), and a scroll never hides the warning.
    var keepsWarning = false {
        didSet {
            guard keepsWarning != oldValue else { return }
            privateFit = nil
            setNeedsLayout()
        }
    }
    /// The reader is open over the page, or the page is translated (`setMode`).
    private var isReader = false
    private var isTranslated = false
    private var isPostView = false
    /// The glass has the private tint (`setPrivate`).
    var isPrivateTint = false
    /// The phone bar's grabber, inside the glass at its top inner edge (variant B, `PillGrabber`).
    let grabber = PillGrabber()
    /// The tab count VoiceOver hears after the address where the grabber stands for Tabs (the
    /// Tabs button's value); nil elsewhere.
    var tabCountValue: String? {
        didSet { if tabCountValue != oldValue { composeAccessibilityValue() } }
    }
    /// The address as VoiceOver hears it (`display`), before the tab count.
    private var addressValue: String? {
        didSet { if addressValue != oldValue { composeAccessibilityValue() } }
    }
    /// The neighbour tab's host, sliding in during a bar swipe.
    private(set) var incomingHost: UILabel?
    /// The resting host's frame in the glass, for the tests that land a swipe's host on it.
    var restingHostFrame: CGRect { hostLabel.frame }
    /// The resting host's text, and whether all of it shows, for the tests of the narrow pill's
    /// fit: whole (drawn smaller where `restingHostScale` is under 1), or with only the host's
    /// head fading behind a lead that is whole (`restingHostFades`). False when the label cuts
    /// the text itself, or when not even the lead fits.
    var restingHostText: NSAttributedString? { hostLabel.attributedText }
    var restingHostFits: Bool {
        if hostLabel.hostLength != nil { return hostLabel.fit.map { !$0.fades || $0.leadWidth < hostLabel.bounds.width } ?? true }
        return ceil(hostLabel.intrinsicContentSize.width) <= ceil(hostLabel.bounds.width) + 0.5
    }
    /// The host's head fades at the label's edge: it is longer than its room at the smallest size.
    var restingHostFades: Bool { hostLabel.fit?.fades ?? false }
    /// The size the host is drawn at, as a share of its font's (`FixedChoices.pillHostMinimumScale`).
    var restingHostScale: CGFloat { hostLabel.fit?.scale ?? 1 }
    /// The host's label, for the tests of the search sheet's morph (`setMorphScale`).
    var hostLabelView: UILabel { hostLabel }
    #if DEBUG
    /// The glass, and the small pill's host while it shows, for the bar's probe (`ChromeProbe`)
    /// and the tests.
    var glassView: UIView { glass }
    var wideHostView: UILabel? { wideHostShown ? wideHost : nil }
    /// The host the two drawings share, drawn once mid-crossover and revealed at the glass's
    /// leading edge (`applyHostWidening`).
    var wideHostTailView: UIView? { wideHostShown && !hostReveal.isHidden ? hostReveal : nil }
    /// The line `wideHostTailView` shows (drawn plain), and its strips' opacities.
    var hostRevealSourceForTest: HostLabel { wideHostTail }
    var hostRevealOpacitiesForTest: [Float] { hostReveal.opacitiesForTest }
    /// How many times the shared line's image was made, and at which scale.
    var hostRevealLoadsForTest: Int { hostReveal.loadsForTest }
    var hostRevealScaleForTest: CGFloat { hostReveal.scaleForTest }
    /// The resting drawing while it stands in for the resting label (`restingLead`), else that label.
    var restingHostDrawingView: UILabel { wideHostShown && !restLeadReveal.isHidden ? restingLead : hostLabel }
    /// The small pill's drawing as shown: its lead while it stands in mid-crossover
    /// (`wideLead`), else the whole label.
    var smallHostDrawingView: UILabel? { wideHostShown ? (wideLeadReveal.isHidden ? wideHost : wideLead) : nil }
    /// Whether the two drawings share a part (drawn once by `wideHostTail` while they cross over).
    var hostSharedForTest: Bool { wideHostShown && hostShareKey?.share != nil }
    /// The host labels a frame shows (not hidden, not clear), bottom first.
    var shownHostLabelsForTest: [UILabel] {
        glass.contentView.subviews.compactMap { $0 as? HostLabel }.filter { !$0.isHidden && $0.alpha > 0 }
    }
    /// How far the two drawings have crossed over (0 to 1) while the small pill's is shown.
    var hostCrossoverForTest: CGFloat? { wideHostShown ? hostCrossover : nil }
    /// The least room the host keeps from the glass's edges.
    var hostInsetForTest: CGFloat { hostLeading.constant }
    /// Where the resting host started in the glass as the widening began.
    var restingHostLeftForTest: CGFloat { restingHostLeft }
    #if DEBUG
    /// How many times the two lines were compared to find what they share.
    private(set) var hostShareComparisonsForTest = 0
    #endif
    var rimViewForTest: FocusRim { rim }
    /// The width of the glass's content, where the host's drawings are placed.
    var glassContentWidthForTest: CGFloat { glass.contentView.bounds.width }
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrim.frame = bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scrim)
        // The glass is placed by frame (`placeGlass`), not by constraints: the bar's collapse widens
        // it every frame, and a constraint's change would lay the whole pill out each time.
        addSubview(glass)
        Pointer.highlight(self)
        // The resting capsule keeps its height, so its host stops growing at the largest
        // non-accessibility size, as Safari's address field does: past it the text overflowed the
        // capsule and the head truncation left "…Secure — host". The field being typed in grows
        // further, to the largest size whose line its 44 pt hold (33 pt text, 39 pt lines); past it the
        // letters were cut at the bottom. It scrolls sideways.
        hostLabel.maximumContentSizeCategory = .extraExtraExtraLarge

        hostLabel.font = .preferredFont(forTextStyle: .body)
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.textAlignment = .center
        hostLabel.onDrawingChange = { [weak self] in self?.hostDrawingChanged() }
        hostLabel.onLayout = { [weak self] in
            // The phone bar's widening glass moves the label every frame; there is no top band then.
            guard let self, collapseOutset == 0 else { return }
            onHostLayout()
        }
        // Drawn at its size, never stretched to a frame on its way somewhere: a pill that
        // narrows inside a spring (the side pane opening) moved a label whose text was already
        // drawn for the new width, and the default `.redraw` scaled that drawing with the frame.
        hostLabel.contentMode = .center
        hostLabel.lineBreakMode = .byTruncatingHead
        hostLabel.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(hostLabel)
        // The hosts slide inside the capsule during a bar swipe, never past it.
        glass.contentView.clipsToBounds = true

        textField.accessibilityIdentifier = "searchField"
        textField.placeholder = PillWords.placeholder
        // Darker than the system placeholder, which washes out on paper glass.
        textField.attributedPlaceholder = NSAttributedString(
            string: PillWords.placeholder, attributes: [.foregroundColor: Palette.placeholderInk]
        )
        textField.maximumContentSizeCategory = .accessibilityLarge
        textField.font = .preferredFont(forTextStyle: .body, compatibleWith: textField.traitCollection)
        textField.adjustsFontForContentSizeCategory = true
        textField.textColor = Palette.textPrimary
        textField.keyboardType = .webSearch
        textField.returnKeyType = .go
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartInsertDeleteType = .no
        if Self.leanFieldExperiment { applyPredictionTraits(lean: true) }
        textField.clearButtonMode = .never
        textField.rightView = fieldOptions
        textField.rightViewMode = .always
        textField.enablesReturnKeyAutomatically = false
        // The field takes its frame in the same pass as the glass (`placeGlass`), not by
        // constraints: a field bound to a hand-framed glass by constraints lags a pass behind it,
        // and a layout forced in between (the keyboard's) once left its text off-centre for good.
        textField.translatesAutoresizingMaskIntoConstraints = true
        // A long address must scroll inside the field, never widen the pill: the pill's width
        // (750 in the shell) has to beat the text's natural width.
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        glass.contentView.addSubview(textField)
        // The inline completion is drawn on the pill, over the glass: inside the glass's content
        // its colors come out in one tone (the highlight read as gray, never as a selection).
        addressField.completionHost = self

        progressBar.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(progressBar)
        // On the glass, above the host: centred by its margins as the glass changes width.
        grabber.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin]
        glass.contentView.addSubview(grabber)

        addSubview(rim)
        resolveColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (pill: AddressPill, _) in pill.resolveColors() }
        registerForTraitChanges([UITraitDisplayScale.self]) { (pill: AddressPill, _) in pill.displayScaleChanged() }

        let radius = ChromeGeometry.pillHeight / 2
        hostLeading = hostLabel.leadingAnchor.constraint(greaterThanOrEqualTo: glass.contentView.leadingAnchor, constant: Spacing.l)
        hostTrailing = hostLabel.trailingAnchor.constraint(lessThanOrEqualTo: glass.contentView.trailingAnchor, constant: -Spacing.l)
        NSLayoutConstraint.activate([
            hostLabel.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            // Centered unless the indicator or Reload is in the way: a host shifts before it truncates.
            {
                let center = hostLabel.centerXAnchor.constraint(equalTo: glass.contentView.centerXAnchor)
                center.priority = UILayoutPriority(740)
                return center
            }(),
            hostLeading,
            hostTrailing,

            // Along the bottom edge, inside the capsule's straight run.
            progressBar.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: radius - Spacing.xs),
            progressBar.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -(radius - Spacing.xs)),
            progressBar.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -Spacing.xxs),
            progressBar.heightAnchor.constraint(equalToConstant: 2.5),
        ])
        progressBar.layer.cornerRadius = 1.25

        glass.contentView.addSubview(darkPagesButton)
        darkPagesLeading = darkPagesButton.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: Spacing.xxs)
        NSLayoutConstraint.activate([
            darkPagesLeading,
            darkPagesButton.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            darkPagesButton.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            darkPagesButton.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
        ])
        hostClearsGlyphs = hostLabel.leadingAnchor.constraint(greaterThanOrEqualTo: glass.contentView.leadingAnchor, constant: Spacing.xxs)

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:))))

        accessibilityIdentifier = Self.identifier
        accessibilityLabel = PillWords.address
        accessibilityTraits = .button
        accessibilityHint = PillWords.addressHint
        setEditing(false)
        display(url: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setNeedsLayout() {
        contentLayoutPending = true
        super.setNeedsLayout()
    }

    /// Something asked for the pill's layout (`setNeedsLayout`) since its last full pass.
    private var contentLayoutPending = true
    /// The size the glyphs and the host were last laid out for.
    private var contentLaidOutSize = CGSize.zero
    #if DEBUG
    /// Full passes (the glyphs' room and the host's fit), for the tests.
    private(set) var contentLayoutPasses = 0
    #endif

    override func layoutSubviews() {
        super.layoutSubviews()
        placeGlass()
        placeGrabber()
        // The collapse moves the glass alone, every frame, and UIKit then lays the pill out
        // again: the glyphs' room and the host's fit do not change with it, so while the bar is
        // collapsed they wait for a new size or a change that asked for them.
        // The search sheet's morph the same: its steps are placed by hand (`setMorphScale`).
        if collapseOutset > 0 || isPlacingMorph, !contentLayoutPending, bounds.size == contentLaidOutSize { return }
        contentLayoutPending = false
        contentLaidOutSize = bounds.size
        #if DEBUG
        contentLayoutPasses += 1
        #endif
        updateReloadYield()
        updateAppearanceYield()
        fitHostText()
        // The host's resting room, held while the glass widens, follows a rest that changed.
        if hostCollapseRoom.isActive, hostCollapseRoom.constant != max(0, hostRoom) {
            hostCollapseRoom.constant = max(0, hostRoom)
        }
        // The completion is the pill's view but follows the field's text.
        if addressField.showsCompletion { addressField.setNeedsLayout() }
        // The small pill's host follows a host, or a resting fit, that changed under it
        // (`prepareWideHost`): a narrower rest (Forward's slot) can make the two drawings differ.
        if wideHostShown || collapseOutset > 0 {
            glass.contentView.layoutIfNeeded()
            applyHostWidening(hostWidening, wideWidth: wideHostWidth)
        }
    }

    /// The glass, the address field, the rim and the soft ground under them, as drawn: the frame,
    /// less the skinny bar's insets, widened by the collapse's outset. Frames only: the collapse
    /// calls it every frame without laying the pill out.
    private func placeGlass() {
        let drawn = drawnBounds.insetBy(dx: 0, dy: drawnInset)
        if glass.frame != drawn { glass.frame = drawn }
        if let fieldCover, fieldCover.frame.size != drawn.size { fieldCover.frame = CGRect(origin: .zero, size: drawn.size) }
        // Framed in the same pass as the glass: a field bound to a hand-framed glass by
        // constraints lags a pass behind it, and a layout forced in between (the keyboard's) once
        // left its text off-centre for good.
        // The search sheet's morph changes the glass, not the field: it keeps the open size, held at
        // its leading end, and the glass clips it.
        let contentBounds = CGRect(
            origin: .zero, size: morphShare == nil ? drawn.size : CGSize(width: bounds.width, height: max(0, bounds.height - 2 * drawnInset))
        )
        let leading = Spacing.l + Spacing.xs
        // The options' last target is centred on the glass's round end, so a disc in it is
        // concentric with the pill.
        let trailing = max(0, (contentBounds.height - Metrics.tapTarget) / 2)
        fieldOptions.fieldHeight = contentBounds.height
        let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? trailing : leading
        let isRightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
        // One height on every bar, centred in the glass. A field that got shorter with its editor in it
        // (the Duo unfolds: a 48 pt pill, then a 44 pt one under the status bar) had its text scrolled
        // off its middle by UIKit for good (docs/decisions.md, "The address field keeps one height").
        let fieldHeight = Metrics.tapTarget
        addressField.touchHeight = contentBounds.height
        let fieldFrame = CGRect(
            x: x + (isRightToLeft ? drawn.width - contentBounds.width : 0), y: (drawn.height - fieldHeight) / 2,
            width: max(0, contentBounds.width - leading - trailing),
            height: fieldHeight
        )
        if textField.transform.isIdentity {
            if textField.frame != fieldFrame { textField.frame = fieldFrame }
        } else {
            let fieldBounds = CGRect(origin: .zero, size: fieldFrame.size)
            let fieldCenter = CGPoint(x: fieldFrame.midX, y: fieldFrame.midY)
            if textField.bounds != fieldBounds { textField.bounds = fieldBounds }
            if textField.center != fieldCenter { textField.center = fieldCenter }
        }
        // Never in the glass's animation (`playMorph`): they have steps of their own.
        UIView.performWithoutAnimation {
            if rim.frame != drawn { rim.frame = drawn }
            rim.drawStroke()
            scrim.shapes = [drawnBounds]
        }
        addressElement.accessibilityFrameInContainerSpace = drawnBounds
    }

    /// The grabber at the glass's top inner edge, hidden where the host's line (the font's, at the
    /// user's size) would crowd it. Not while the bar collapses: it has faded by then, and its
    /// margins keep it centred as the glass widens.
    private func placeGrabber() {
        guard collapseOutset == 0 else { return }
        let content = glass.contentView.bounds
        grabber.place(in: content, hostTextTop: content.midY - hostLabel.font.lineHeight / 2)
    }

    private func composeAccessibilityValue() {
        let value = [addressValue, tabCountValue].compactMap { $0 }.joined(separator: ", ")
        accessibilityValue = value.isEmpty ? nil : value
    }

    // MARK: The phone bar's collapse

    /// How far the glass reaches past the pill's frame on each side.
    private(set) var collapseOutset: CGFloat = 0
    /// The host's width while the glass widens: its resting room, so the collapse never fits or
    /// draws its text again (`setCollapseOutset`; kept current by `layoutSubviews`).
    private lazy var hostCollapseRoom: NSLayoutConstraint = hostLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 0)

    /// The pill's frame widened by the collapse's outset: what is drawn, and what takes a tap.
    private var drawnBounds: CGRect {
        morphShare.map(drawnBounds) ?? bounds.insetBy(dx: -collapseOutset, dy: 0)
    }
    private func drawnBounds(_ share: CGSize) -> CGRect {
        // From the pill's corner, which `SearchSheetGeometry.transform` moves: in an animation UIKit's
        // glass draws from its own left edge, so one that shrank about its middle stood to the left.
        CGRect(x: bounds.minX, y: bounds.minY, width: share.width * bounds.width, height: share.height * bounds.height)
    }

    /// The phone bar's collapse widens the glass past the pill's frame, the same on both sides
    /// (`ChromeGeometry.phoneBarPill`), frame by frame with the bar's transform. The frame stays
    /// as it rests, and so do the host's room and text: only the glass's frame, the rim's and the
    /// soft ground's move, never a constraint, so nothing lays out the pill or the chrome mid-scroll.
    /// - Parameters:
    ///   - widening: how far the small pill's widening has gone (0 none, 1 the whole row): the
    ///     host's resting drawing gives way to the small pill's over it (`applyHostWidening`).
    ///   - wideWidth: the glass's width once wide, in the pill's own points (the row's width).
    func setCollapseOutset(_ outset: CGFloat, widening: CGFloat = 0, wideWidth: CGFloat = 0) {
        let outset = max(0, outset)
        let holdsHostRoom = outset > 0
        if holdsHostRoom != hostCollapseRoom.isActive {
            if holdsHostRoom { hostCollapseRoom.constant = max(0, hostRoom) }
            hostCollapseRoom.isActive = holdsHostRoom
        }
        if abs(outset - collapseOutset) > 0.01 || (outset == 0 && collapseOutset != 0) {
            collapseOutset = outset
            placeGlass()
        }
        applyHostWidening(outset > 0 ? widening : 0, wideWidth: wideWidth)
    }

    // MARK: The small pill's host

    /// The resting host's text, font or host changed (a new page, a mode, a translation, the text
    /// size) while the bar is collapsed: the pill's next layout is a full one, which fits the
    /// host again and places the small pill's drawing for it, even with nothing else changed.
    private func hostDrawingChanged() {
        guard collapseOutset > 0 || wideHostShown else { return }
        contentLayoutPending = true
        setNeedsLayout()
    }

    /// The display's scale changed (a window moved to another screen): drop the cached crossover
    /// geometry, share and wide-host fit and lay the pill and its glass content out on the new
    /// pixel grid (`layoutSubviews` then re-applies any active widening).
    private func displayScaleChanged() {
        crossoverGeometry = nil
        hostShareKey = nil
        wideHostKey = nil
        hostLabel.invalidateIntrinsicContentSize()
        glass.contentView.setNeedsLayout()
        setNeedsLayout()
    }

    /// The host as the small pill shows it, fitted to the wide glass: shown only where that
    /// differs from the resting drawing (a lead in words, a host no longer drawn smaller or cut).
    private lazy var wideHost: HostLabel = {
        let label = Self.wideHostLabel()
        glass.contentView.insertSubview(label, aboveSubview: hostLabel)
        return label
    }()
    /// What the two drawings share (the host, or all of the line) is drawn once through the
    /// widening, by `hostReveal`: the small pill's line drawn plain by `wideHostTail` (its host
    /// from the end, whole, from the first shared character; never shown itself), revealed at the
    /// glass's leading edge behind the same fade the host has at rest, so the text always fills
    /// the pill. Only what differs crosses over: the leads, `restingLead` (the resting drawing up
    /// to there, standing in for `hostLabel`) and `wideLead` (the small pill's, up to there,
    /// standing in for `wideHost`), both at the glass's leading edge. Two drawings of the same
    /// letters on each other read bolder (their soft edges add up), however well they lie. All of
    /// it shows only while the two cross over: at either rest one label alone shows, whole
    /// (`applyHostWidening`).
    private lazy var wideHostTail: HostLabel = {
        let label = Self.wideHostLabel()
        label.drawsPlain = true
        // Never shown: a trait that redraws it has the pill copy it again on its next layout.
        label.onTraitRedraw = { [weak self] in self?.hostDrawingChanged() }
        glass.contentView.insertSubview(label, aboveSubview: wideHost)
        return label
    }()
    private lazy var hostReveal: HostReveal = {
        let view = HostReveal()
        view.isHidden = true
        glass.contentView.insertSubview(view, aboveSubview: wideHostTail)
        return view
    }()
    /// The leads as shown mid-crossover: `restingLead` and `wideLead` are drawn, never shown
    /// themselves, and revealed so, each faded at its end where the host's head is cut.
    private lazy var restLeadReveal: HostReveal = {
        let view = HostReveal()
        view.isHidden = true
        glass.contentView.insertSubview(view, aboveSubview: hostReveal)
        return view
    }()
    private lazy var wideLeadReveal: HostReveal = {
        let view = HostReveal()
        view.isHidden = true
        glass.contentView.insertSubview(view, aboveSubview: restLeadReveal)
        return view
    }()
    private lazy var restingLead: HostLabel = {
        let label = Self.wideHostLabel()
        label.onTraitRedraw = { [weak self] in self?.hostDrawingChanged() }
        glass.contentView.insertSubview(label, aboveSubview: hostLabel)
        return label
    }()
    /// The small pill's drawing up to the shared part, standing in for `wideHost` (drawn whole,
    /// for the rest after the crossover) while the two cross over.
    private lazy var wideLead: HostLabel = {
        let label = Self.wideHostLabel()
        label.onTraitRedraw = { [weak self] in self?.hostDrawingChanged() }
        glass.contentView.insertSubview(label, aboveSubview: wideHost)
        return label
    }()
    private static func wideHostLabel() -> HostLabel {
        let label = HostLabel()
        label.textAlignment = .center
        label.contentMode = .center
        label.isAccessibilityElement = false
        label.isUserInteractionEnabled = false
        // Placed by hand each frame (`applyHostWidening`): resized with the glass, a transformed
        // view's bounds drift by fractions of a point, and each drift drew its text again.
        label.autoresizingMask = []
        label.isHidden = true
        return label
    }
    /// What the two drawings share, for the labels' widths it was found at (`hostShare`): found
    /// once per widening, not per frame.
    private var hostShareKey: (rest: CGFloat, wide: CGFloat, share: HostShare?)?
    /// Cached carets, lead spans and resting host start for the active crossover
    /// (`resolveCrossoverGeometry`): recomputed only when a drawing, width, resting inset or
    /// share changes.
    private var crossoverGeometry: CrossoverGeometry?
    /// Whether the pill currently shows a search query rather than a host (`display(url:)`).
    private var isSearchQuery = false
    /// What `wideHost` was fitted from: the resting label's text, the room, the font, and whether
    /// the resting label draws its text whole (a narrower rest can draw the same text smaller).
    private var wideHostKey: (text: NSAttributedString?, room: CGFloat, font: UIFont?, restWhole: Bool)?
    /// The small pill's drawing differs from the resting one (`prepareWideHost`).
    private var wideHostDiffers = false
    private var wideHostShown = false
    /// The glass's content clipped before the small pill's host showed (`setMorphScale` owns it).
    private var contentClippedBeforeWidening = true
    /// The last widening and wide width the host was placed for.
    private var hostWidening: CGFloat = 0
    private var wideHostWidth: CGFloat = 0
    private var hostCrossover: CGFloat = 0
    /// Where the resting host starts in the glass at widening 0 (`restingHostStart`).
    private var restingHostLeft: CGFloat = 0

    /// The host's text over the small pill's widening, `widening` from 0 (as it rests) to 1 (the
    /// whole row). Where the small pill shows the host differently (the words "Not Secure" back
    /// beside it, a long host no longer drawn smaller or faded at its head), the two drawings
    /// cross over the widening: the resting one fades out as the small pill's fades in, their ends
    /// kept together and their letters the same size, so the site's name never jumps and nothing
    /// is measured, laid out or drawn per frame (transforms and alpha only). The text is fitted
    /// once per collapse, as the widening starts. Where both are the same, nothing happens at all.
    private func applyHostWidening(_ widening: CGFloat, wideWidth: CGFloat) {
        let e = min(max(widening, 0), 1)
        hostWidening = e
        wideHostWidth = wideWidth
        guard e > 0, wideWidth > bounds.width, !isEditing, !isSlidingHost else { return endHostWidening() }
        // The resting host's fit follows its label's width: the pill's full layout pass lays the
        // glass's content out before it asks (`layoutSubviews`), so a rest that narrowed is read
        // at its new width, and a host the small pill draws the same costs no layout per frame.
        prepareWideHost(wideWidth: wideWidth)
        guard wideHostDiffers else { return endHostWidening() }
        if !wideHostShown {
            wideHostShown = true
            wideHost.isHidden = false
            // Both drawings stay inside the glass while it is narrower than the small pill's.
            contentClippedBeforeWidening = glass.contentView.clipsToBounds
            glass.contentView.clipsToBounds = true
        }
        // The frames as this frame lays them out: the glass was just placed.
        glass.contentView.layoutIfNeeded()
        let rest = hostLabel.bounds.width, wide = wideHost.bounds.width
        let restScale = hostLabel.fit?.scale ?? 1, wideScale = wideHost.fit?.scale ?? 1
        // The letters the same size in both: the resting drawing grows as the small pill's does.
        let k = 1 + (wideScale / restScale - 1) * e
        // Their ends together, from the resting end to the small pill's, which is centred in the
        // glass as the resting host is in the resting pill.
        // Both never past the glass's end as it is now. The two drawings share the end and the
        // letters' size in every frame, so the host's own letters lie on each other and only the
        // part that differs (the lead in words, the faded head) crosses over; the small pill's
        // head may reach past the glass's start while it is narrower, and the glass clips it.
        // The ends are the drawn text's, not the labels': a text drawn smaller sits centred in
        // its label (`HostLabel.drawnTrailingInset`).
        let content = glass.contentView.bounds.width, lead = hostLeading.constant
        // Centred in the glass as it is now, on the resting host's line.
        let wideCenter = CGPoint(x: content / 2, y: hostLabel.center.y)
        if wideHost.center != wideCenter { wideHost.center = wideCenter }
        let restHalf = rest / 2 - hostLabel.drawnTrailingInset, wideHalf = wide / 2 - wideHost.drawnTrailingInset
        let restEnd = hostLabel.center.x + restHalf, wideEnd = content / 2 + wideHalf
        let end = min(restEnd + (wideEnd - restEnd) * e, content - lead)
        let m = k * restScale / wideScale
        // Their baselines together too, from the resting one's to the small pill's: each label
        // places its own drawing on a whole point, which the two scales would part, and a lead's
        // symbol or word can make one line taller than the other.
        let restBase = hostLabel.drawnBaselineOffset, wideBase = wideHost.drawnBaselineOffset
        let base = hostLabel.center.y + restBase + (wideHost.center.y + wideBase - hostLabel.center.y - restBase) * e
        let share = hostShare()
        let geometry = resolveCrossoverGeometry(share: share)
        restingHostLeft = geometry.restingHostLeft
        let restTransform = CGAffineTransform(
            translationX: end - (hostLabel.center.x + k * restHalf), y: base - (hostLabel.center.y + k * restBase)
        ).scaledBy(x: k, y: k)
        let wideTransform = CGAffineTransform(
            translationX: end - (wideHost.center.x + m * wideHalf), y: base - (wideHost.center.y + m * wideBase)
        ).scaledBy(x: m, y: m)
        guard let share, let shared = geometry.shared else {
            // Nothing shared (a line set differently, a search's words, or a non-LTR shared run):
            // the two drawings cross over whole. The small pill's is never cut at the glass's
            // start (the glass can be narrower than it well into the widening): the crossover goes
            // no further than the glass holds it, none while its start is outside the glass, all
            // once it is three insets inside (or where it ends, if that is nearer).
            let wideStart = end - m * (wideHalf + wide / 2)
            let finalStart = min(wideWidth / 2 + wideHalf, wideWidth - lead) - (wideHalf + wide / 2)
            let ramp = max(1, min(finalStart, 3 * lead))
            let crossover = e >= 1 ? 1 : min(e, min(max(wideStart / ramp, 0), 1))
            hostCrossover = crossover
            UIView.performWithoutAnimation {
                hostLabel.transform = restTransform
                wideHost.transform = wideTransform
                hostLabel.alpha = min(1, 2 * (1 - crossover))
                wideHost.alpha = min(1, 2 * crossover)
                for view in [restLeadReveal, wideLeadReveal, hostReveal] where !view.isHidden { view.isHidden = true }
            }
            return
        }
        // The crossover runs with the widening, the leads at the glass's leading edge: nothing
        // waits for the small pill's line to fit.
        let crossover = e
        hostCrossover = crossover
        let hostStart = shared.hostStart, restLead = shared.restLead, wideLead = shared.wideLead
        func onGlass(_ label: UIView, _ t: CGAffineTransform, _ x: CGFloat) -> CGFloat {
            label.center.x + t.tx + t.a * (x - label.bounds.width / 2)
        }
        // The text's leading edge follows the glass's: from where the resting host sits at
        // widening 0 to the small pill's inset, as far from the glass's leading edge as the
        // widening has gone (the resting label itself drifts right as the glass widens, its room
        // centred; the text does not). Where a line fits whole, it starts where it is centred
        // instead (`leadStart`).
        let edge = restingHostLeft + (lead - restingHostLeft) * e
        let leadWidth = k * restLead.width * (1 - crossover) + m * wideLead.width * crossover
        let hostOnGlass = onGlass(wideHost, wideTransform, hostStart)
        // The lead at the edge, or where the line puts it once the line fits; the host after it,
        // its head cut there and faded over the fade's width, as at rest.
        let leadStart = max(edge, hostOnGlass - leadWidth)
        let cut = leadStart + leadWidth
        let hidden = cut - hostOnGlass
        let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
        // The fade narrows to nothing as the head comes whole into the glass, so the line goes
        // from cut to whole without a step; where the resting head was cut by less than a fade,
        // it narrows from that much, so the first frame is the rest's own fade.
        let restHidden = shared.restHidden
        let fade = fadeWidth * min(1, max(hidden, 0) / min(fadeWidth, max(restHidden, 0.5)))
        UIView.performWithoutAnimation {
            hostLabel.transform = restTransform
            wideHost.transform = wideTransform
            // Each part set as the widening starts and drawn while hidden: a drawing shown first
            // mid-crossover would draw on the scroll's frame.
            restingLead.part = .before(share.rest)
            self.wideLead.part = .before(share.wide)
            wideHostTail.part = .from(share.wide)
            for (label, model) in [(restingLead, hostLabel), (self.wideLead, wideHost), (wideHostTail, wideHost)] {
                // Exactly where the label each stands for is, whatever resized the glass since.
                if label.bounds != model.bounds { label.bounds = model.bounds }
                if label.center != model.center { label.center = model.center }
                label.layer.displayIfNeeded()
            }
            wideHost.layer.displayIfNeeded()
            if self.crossoverGeometry?.key.wideGeneration != self.wideHost.drawGeneration {
                self.crossoverGeometry?.key.wideGeneration = self.wideHost.drawGeneration
            }
            // Each image made once: again only if its line drew again, or its label or strip
            // span changed. The host's strips cover the head the crossover can cut at its start
            // plus a fade, from a point before its first letter (a glyph can reach past its
            // origin), and the line past that is one layer; the leads are stripped whole.
            func show(_ reveal: HostReveal, _ label: HostLabel, from: CGFloat, to: CGFloat) {
                if reveal.bounds != label.bounds { reveal.bounds = label.bounds }
                if reveal.center != label.center { reveal.center = label.center }
                let loaded = reveal.source
                if loaded == nil || loaded?.label != ObjectIdentifier(label) || loaded?.generation != label.drawGeneration
                    || loaded?.from != from || loaded?.to != to {
                    reveal.load(label, from: from, to: to)
                }
            }
            show(hostReveal, wideHostTail, from: hostStart - 1, to: shared.hostStripEnd)
            show(restLeadReveal, restingLead, from: restLead.start - 1, to: restLead.start + restLead.width + 1)
            show(wideLeadReveal, self.wideLead, from: wideLead.start - 1, to: wideLead.start + wideLead.width + 1)
            // At either rest, no crossover running (none yet, or all of it), one label alone:
            // the resting drawing or the small pill's, each whole. The shared drawing and the
            // leads show only while the two cross over, so a resting bar is the plain label by
            // construction.
            guard crossover > 0, crossover < 1 else {
                let small = crossover >= 1
                hostLabel.alpha = small ? 0 : 1
                wideHost.alpha = small ? 1 : 0
                for view in [restLeadReveal, wideLeadReveal, hostReveal] where !view.isHidden { view.isHidden = true }
                return
            }
            hostLabel.alpha = 0
            wideHost.alpha = 0
            // One of the two leads always fully drawn: the small pill's comes in over the first
            // half, the resting one leaves over the second, so a lead never lightens midway.
            // Both leads start at the edge; the host's head is cut after the lead's width as far
            // as the crossover has gone, so the wider lead (the warning's words) is revealed from
            // its start as it comes in, its end faded where the host's head fades in, and the
            // narrower one never meets the host. Each fade narrows to nothing as its lead comes
            // whole, so at either end each lead is whole.
            let hasLeads = share.rest > 0 || share.wide > 0
            for (reveal, label, model, span, transform, scale, alpha) in [
                (restLeadReveal, restingLead, hostLabel as HostLabel, restLead, restTransform, k, min(1, 2 * (1 - crossover))),
                (wideLeadReveal, self.wideLead, wideHost, wideLead, wideTransform, m, min(1, 2 * crossover)),
            ] {
                let placed = transform.concatenating(CGAffineTransform(translationX: leadStart - onGlass(model, transform, span.start), y: 0))
                // The label stays hidden (its pixels are the reveal's); placed and faded the same,
                // for the bar's probe and the tests.
                label.transform = placed
                label.alpha = alpha
                reveal.transform = placed
                reveal.alpha = alpha
                let over = leadStart + scale * span.width - cut
                let leadFade = min(fadeWidth, max(over, 0))
                reveal.reveal { x in
                    guard over > 0 else { return 1 }
                    let at = model.center.x + placed.tx + placed.a * (x - model.bounds.width / 2)
                    return leadFade > 0.001 ? (cut - at) / leadFade : (at < cut ? 1 : 0)
                }
                reveal.isHidden = !hasLeads
            }
            hostReveal.transform = wideTransform
            hostReveal.reveal { x in
                guard hidden > 0 else { return 1 }
                let at = onGlass(wideHost, wideTransform, x)
                return fade > 0.001 ? (at - cut) / fade : (at >= cut ? 1 : 0)
            }
            hostReveal.isHidden = false
        }
    }

    /// What the two drawings share mid-crossover: the first shared character in each.
    struct HostShare: Equatable {
        let rest: Int
        let wide: Int
    }

    /// Carets, lead spans and resting host start for one prepared pair of drawings, widths,
    /// resting insets and share (`resolveCrossoverGeometry`).
    private struct CrossoverGeometry {
        struct Key {
            var restGeneration: Int
            var wideGeneration: Int
            let restText: NSAttributedString?
            let wideText: NSAttributedString?
            let restWidth: CGFloat
            let wideWidth: CGFloat
            let restGlassWidth: CGFloat
            let restLeft: CGFloat
            let restRight: CGFloat
            let displayScale: CGFloat
            let share: HostShare?

            func matches(_ other: Key) -> Bool {
                restGeneration == other.restGeneration
                    && wideGeneration == other.wideGeneration
                    && restText === other.restText
                    && wideText === other.wideText
                    && restWidth == other.restWidth
                    && wideWidth == other.wideWidth
                    && restGlassWidth == other.restGlassWidth
                    && restLeft == other.restLeft
                    && restRight == other.restRight
                    && displayScale == other.displayScale
                    && share == other.share
            }
        }

        struct Shared {
            let hostStart: CGFloat
            let restLead: (start: CGFloat, width: CGFloat)
            let wideLead: (start: CGFloat, width: CGFloat)
            let restHidden: CGFloat
            let hostStripEnd: CGFloat
        }

        var key: Key
        let restingHostLeft: CGFloat
        let shared: Shared?
    }

    /// Carets, lead spans and resting host start for the current drawings and share, recomputed
    /// only when a drawing, width, resting inset or share changes.
    private func resolveCrossoverGeometry(share: HostShare?) -> CrossoverGeometry {
        let restFit = hostLabel.drawing, wideFit = wideHost.drawing
        let restWidth = hostLabel.bounds.width, wideWidth = wideHost.bounds.width
        let restGlassWidth = bounds.width
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let leading = max(hostLeading.constant, hostClearsGlyphs.isActive ? hostClearsGlyphs.constant : 0)
        let trailing = -hostTrailing.constant
        let restLeft = rtl ? trailing : leading
        let restRight = rtl ? leading : trailing
        let key = CrossoverGeometry.Key(
            restGeneration: hostLabel.drawGeneration,
            wideGeneration: wideHost.drawGeneration,
            restText: restFit?.text,
            wideText: wideFit?.text,
            restWidth: restWidth,
            wideWidth: wideWidth,
            restGlassWidth: restGlassWidth,
            restLeft: restLeft,
            restRight: restRight,
            displayScale: traitCollection.displayScale,
            share: share
        )
        if let cached = crossoverGeometry, cached.key.matches(key) { return cached }
        let restingLeft = restingHostStart(labelWidth: restWidth, restGlassWidth: restGlassWidth, left: restLeft, right: restRight)
        // A drawing whose head fades draws its lead apart from its host: shared there is the host.
        func leadLength(_ label: HostLabel) -> Int { (label.attributedText?.length ?? 0) - (label.hostLength ?? 0) }
        let shared: CrossoverGeometry.Shared?
        if let share, let restFit, let wideFit,
           !restFit.fades || share.rest == leadLength(hostLabel),
           !wideFit.fades || share.wide == leadLength(wideHost),
           let hostStart = wideHost.caretX(share.wide) {
            let restCaret = hostLabel.caretX(share.rest)
            // Where each drawing's lead starts and how wide it is, in its own points: a head that
            // fades draws its lead from the label's start; a whole line is centred.
            let restLead: (start: CGFloat, width: CGFloat)
            if restFit.fades {
                restLead = (0, restFit.leadWidth)
            } else {
                let start = restFit.centredOrigin(in: restWidth)
                restLead = (start, max(0, (restCaret ?? start) - start))
            }
            let wideLead: (start: CGFloat, width: CGFloat)
            if wideFit.fades {
                wideLead = (0, wideFit.leadWidth)
            } else {
                let start = wideFit.centredOrigin(in: wideWidth)
                wideLead = (start, max(0, hostStart - start))
            }
            let restHidden = restLead.start + restLead.width - (restCaret ?? 0)
            let m = restFit.scale / wideFit.scale
            let restEnd = restingLeft + restWidth - hostLabel.drawnTrailingInset
            let end = min(restEnd, restGlassWidth - hostLeading.constant)
            let wideHalf = wideWidth / 2 - wideHost.drawnTrailingInset
            let wideMid = end - m * wideHalf
            let hostOnGlass = wideMid + m * (hostStart - wideWidth / 2)
            let cut = max(restingLeft, hostOnGlass - restLead.width) + restLead.width
            let cutOnLine = (cut - wideMid) / m + wideWidth / 2
            let hostStripEnd = min(wideWidth, cutOnLine + CGFloat(FixedChoices.pillHostFadeWidth) / m + 1)
            shared = CrossoverGeometry.Shared(
                hostStart: hostStart, restLead: restLead, wideLead: wideLead, restHidden: restHidden, hostStripEnd: hostStripEnd
            )
        } else {
            shared = nil
        }
        let geometry = CrossoverGeometry(key: key, restingHostLeft: restingLeft, shared: shared)
        crossoverGeometry = geometry
        return geometry
    }

    /// Where `hostLabel` starts from the glass's left edge at widening 0 (under `hostLeading`,
    /// `hostClearsGlyphs`, `hostTrailing` and the centred constraint), independent of how far the
    /// glass is currently widened.
    private func restingHostStart(labelWidth: CGFloat, restGlassWidth: CGFloat, left: CGFloat, right: CGFloat) -> CGFloat {
        let room = max(0, restGlassWidth - left - right)
        let width = min(labelWidth, room)
        let x = min(max((restGlassWidth - width) / 2, left), restGlassWidth - right - width)
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : hostLabel.contentScaleFactor
        guard scale > 1 else { return x }
        return (x * scale).rounded() / scale
    }

    /// The most the two drawings share: the longest end of their texts alike in letters and look,
    /// where both lines set it the same way (the same glyphs at the same places from the line's
    /// end), both can hand it over between whole glyphs (never inside a ligature or a composed
    /// character), and the shared run is wholly left-to-right. A drawing whose host's head fades
    /// draws its lead apart from the line, so there the share is the host at most. Nil for search
    /// words or where nothing can be shared: the two then cross over whole. Found once per pair
    /// of label widths.
    private func hostShare() -> HostShare? {
        let restWidth = hostLabel.bounds.width, wideWidth = wideHost.bounds.width
        if let key = hostShareKey, key.rest == restWidth, key.wide == wideWidth { return key.share }
        let share = findHostShare()
        hostShareKey = (restWidth, wideWidth, share)
        return share
    }

    private func findHostShare() -> HostShare? {
        // Search words (e.g. a private search query) always cross over whole, never through the
        // host's shared reveal.
        guard !isSearchQuery,
              let host = hostLabel.hostLength, let restText = hostLabel.attributedText, let wideText = wideHost.attributedText,
              let restDrawing = hostLabel.drawing, let wideDrawing = wideHost.drawing else { return nil }
        var most = Self.sameEndLength(restText, wideText)
        if restDrawing.fades || wideDrawing.fades { most = min(most, host) }
        // The longest end both lines set alike: an end set alike stays so shortened, so it is
        // found by halving (a few comparisons of the lines, however long the text), then
        // shortened to where both can hand it over between whole glyphs.
        var shared = 0
        while shared < most {
            let mid = (shared + most + 1) / 2
            #if DEBUG
            hostShareComparisonsForTest += 1
            #endif
            if HostLabel.setAlike(hostLabel, wideHost, last: mid) { shared = mid } else { most = mid - 1 }
        }
        while shared > 0, !(hostLabel.canSplit(at: restText.length - shared) && wideHost.canSplit(at: wideText.length - shared)) {
            shared -= 1
        }
        guard shared > 0 else { return nil }
        // The shared reveal cuts and fades from the shared run's logical start rightward, so the
        // revealed run must be wholly left-to-right with its visual start at its logical start.
        if !(hostLabel.isLeftToRightShare(from: restText.length - shared) && wideHost.isLeftToRightShare(from: wideText.length - shared)) {
            // An RTL lead that shared trailing characters ahead of an LTR host: share only the
            // host when it is wholly left-to-right, else cross over whole.
            guard shared > host,
                  hostLabel.canSplit(at: restText.length - host), wideHost.canSplit(at: wideText.length - host),
                  hostLabel.isLeftToRightShare(from: restText.length - host),
                  wideHost.isLeftToRightShare(from: wideText.length - host) else { return nil }
            shared = host
        }
        return HostShare(rest: restText.length - shared, wide: wideText.length - shared)
    }

    /// How many last characters two texts share, letter and look alike.
    private static func sameEndLength(_ a: NSAttributedString, _ b: NSAttributedString) -> Int {
        let x = Array(a.string.utf16), y = Array(b.string.utf16)
        var length = 0
        while length < min(x.count, y.count), x[x.count - 1 - length] == y[y.count - 1 - length] { length += 1 }
        while length > 0 {
            let endA = a.attributedSubstring(from: NSRange(location: a.length - length, length: length))
            let endB = b.attributedSubstring(from: NSRange(location: b.length - length, length: length))
            if endA.isEqual(to: endB) { return length }
            length -= 1
        }
        return 0
    }

    /// The resting drawing back alone (the bar came back, the field opened).
    private func endHostWidening() {
        guard wideHostShown else { return }
        wideHostShown = false
        glass.contentView.clipsToBounds = contentClippedBeforeWidening
        wideHost.isHidden = true
        wideHost.alpha = 0
        wideHost.transform = .identity
        wideHostTail.isHidden = true
        hostReveal.isHidden = true
        restLeadReveal.isHidden = true
        wideLeadReveal.isHidden = true
        hostLabel.transform = .identity
        hostLabel.alpha = isEditing ? 0 : 1
    }

    /// Fits `wideHost` to the wide glass's room (its ends only: Reload and the glyphs are gone by
    /// then), once per text, room and font: as the widening starts, and again only when the host
    /// changes under the small pill.
    /// The resting label's text's own width, measured once per text and font (a search's words:
    /// `prepareWideHost` asks every frame of the widening).
    private func plainTextWidth() -> CGFloat {
        guard let text = hostLabel.attributedText else { return 0 }
        if let last = plainWidth, last.text === text, last.font == hostLabel.font { return last.width }
        let width = ceil(Self.width(of: text, font: hostLabel.font))
        plainWidth = (text, hostLabel.font, width)
        return width
    }
    private var plainWidth: (text: NSAttributedString, font: UIFont?, width: CGFloat)?

    private func prepareWideHost(wideWidth: CGFloat) {
        let room = max(0, wideWidth - 2 * hostLeading.constant)
        // Drawn whole where it rests: no fit (smaller or faded) for a host, and for a plain label
        // (a search's words) its text inside the label, which otherwise cuts it.
        let restWhole = hostLabel.fit == nil && (hostLabel.hostLength != nil || plainTextWidth() <= ceil(hostLabel.bounds.width) + 0.5)
        if let key = wideHostKey, key.text === hostLabel.attributedText, key.room == room, key.font == hostLabel.font,
           key.restWhole == restWhole { return }
        wideHostKey = (hostLabel.attributedText, room, hostLabel.font, restWhole)
        guard let text = hostText(room: room), text.length > 0 else {
            wideHostDiffers = false
            return
        }
        // The same drawing: the same text, drawn whole at its size where it rests.
        wideHostDiffers = !((hostLabel.attributedText.map { text.isEqual(to: $0) } ?? false) && restWhole)
        guard wideHostDiffers else { return }
        let natural = Self.width(of: text, font: hostLabel.font)
        let size = CGSize(width: min(natural, room), height: hostLabel.bounds.height)
        let content = glass.contentView.bounds
        for label in [wideHost, wideLead, wideHostTail] {
            label.font = hostLabel.font
            label.textColor = hostLabel.textColor
            label.lineBreakMode = hostLabel.lineBreakMode
            label.attributedText = text
            label.hostLength = hostLabel.hostLength
            label.transform = .identity
            label.frame = CGRect(x: content.midX - size.width / 2, y: hostLabel.center.y - size.height / 2, width: size.width, height: size.height)
        }
        // The resting drawing, to stand in for the resting label while the two cross over.
        restingLead.font = hostLabel.font
        restingLead.textColor = hostLabel.textColor
        restingLead.lineBreakMode = hostLabel.lineBreakMode
        restingLead.attributedText = hostLabel.attributedText
        restingLead.hostLength = hostLabel.hostLength
        restingLead.transform = .identity
        restingLead.bounds = hostLabel.bounds
        restingLead.center = hostLabel.center
        hostShareKey = nil
        crossoverGeometry = nil
    }

    /// The widened glass takes taps too: the collapsed pill is a tap anywhere on it.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if collapseOutset > 0 { return drawnBounds.contains(point) }
        guard morphShare != nil else { return super.point(inside: point, with: event) }
        // Laid out open, drawn narrower on its way: past the glass's end is the page.
        let drawn = (playsMorph ? glass.layer.presentation()?.frame : nil) ?? drawnBounds
        return point.x >= drawn.minX && point.x < drawn.maxX && super.point(inside: point, with: event)
    }

    /// VoiceOver's frame for the collapsed pill is the glass it sees, not the narrower frame.
    override var accessibilityFrame: CGRect {
        get { collapseOutset > 0 ? UIAccessibility.convertToScreenCoordinates(drawnBounds, in: self) : super.accessibilityFrame }
        set { super.accessibilityFrame = newValue }
    }

    /// The whole host while it fits, else the site alone: "developer.apple.com" becomes
    /// "apple.com" before anything is cut (owner, 2026-12-07: "the url gets truncated weird").
    /// The whole host counts as fitting with its lead at its shortest (a lead word as its symbol),
    /// so a subdomain goes only when not even the symbol makes room for it; the fits below then
    /// start again with the site ("Reader — apple.com"). Measured once per text, room and font.
    /// The collapsed bar keeps the form the resting one chose, so a scroll never changes the host.
    private func chooseHostForm() {
        guard let site = siteTexts, let whole = wholeHostTexts.mustFit, yieldWidth > 0 else { return }
        let room = hostRoom
        if let last = formChoice, last.text === whole, last.font == hostLabel.font, last.room == room || isCompact { return }
        formChoice = (whole, room, hostLabel.font)
        let alone = Self.width(of: whole, font: hostLabel.font) > room
        guard alone != usesSiteAlone else { return }
        usesSiteAlone = alone
        hostLabel.attributedText = alone ? site.resting : wholeHostTexts.resting
        if hostLabel.lineBreakMode != restingTruncation { hostLabel.lineBreakMode = restingTruncation }
    }

    /// How the label cuts the resting text when it must (`fitHostText` changes it for a lead's
    /// short form). The placeholder reads from its start: cut at its head it read "…rch or enter
    /// address" on the SE at the largest text sizes (design review, 2026-12-07).
    private var restingTruncation: NSLineBreakMode {
        url == nil ? .byTruncatingTail : isPrivateTint ? .byTruncatingMiddle : .byTruncatingHead
    }

    /// A narrow pill (the inner screen's portrait with the side pane open) has no room for
    /// "Not Secure — host": cut at the head it read "…ure — localhost". There the warning
    /// becomes its symbol and the host stays whole.
    private func fitHostText() {
        chooseHostForm()
        let shrinks = shrinksPlaceholder && url == nil
        if hostLabel.adjustsFontSizeToFitWidth != shrinks {
            hostLabel.adjustsFontSizeToFitWidth = shrinks
            hostLabel.minimumScaleFactor = shrinks ? CGFloat(FixedChoices.topBarPlaceholderMinScale) : 0
            hostLabel.baselineAdjustment = shrinks ? .alignCenters : .alignBaselines
        }
        // A private page with a known site takes the same fit on every pill, not only the phone
        // bar's: the word Private gives way before the site's name does.
        if fitsNarrowRow || hostParts?.isRegistrable == true, let plain = privateUnmarked, yieldWidth > 0 {
            return fitPrivateHost(plain, compact: privateCompactUnmarked)
        }
        guard lead != nil, let full = restingText, let compact = compactText, yieldWidth > 0 else { return updateHostFade() }
        // Wherever the words do not fit (the top bar's narrow pill, or beside Reload, Page
        // Appearance or the Messages glyph), the lead word gives way to its symbol before the host
        // is cut: never "…ader — host". Measured once per text and room; layout passes reuse it.
        let room = hostRoom
        let wanted: NSAttributedString
        if let fit = leadFit, fit.room == room, fit.font == hostLabel.font, fit.full.isEqual(to: full) {
            wanted = fit.result
        } else {
            wanted = leadText(full: full, compact: compact, room: room)
            leadFit = (full, room, hostLabel.font, wanted)
        }
        if hostLabel.attributedText != wanted { hostLabel.attributedText = wanted }
        updateHostFade()
    }

    /// The lead in words while the words and the host fit `room`, else its symbol.
    private func leadText(full: NSAttributedString, compact: NSAttributedString, room: CGFloat) -> NSAttributedString {
        // The label's own width follows its text, so measure against the capsule's room.
        if Self.width(of: full, font: hostLabel.font) <= room { return full }
        // Where even the symbol and the whole host do not fit, the symbol stays whole and the
        // label draws the host smaller, then fades its head (`HostLabel`).
        return compact
    }

    /// The text the host's label shows in `room`, as `fitHostText` fits it there, without
    /// touching the label: the small pill's host in the wide glass (`prepareWideHost`). The
    /// resting form (the whole host or the site alone) stays as the resting bar chose it.
    private func hostText(room: CGFloat) -> NSAttributedString? {
        if fitsNarrowRow || hostParts?.isRegistrable == true, let plain = privateUnmarked, yieldWidth > 0 {
            return privateHostText(plain, compact: privateCompactUnmarked, room: room)
        }
        if lead != nil, let full = restingText, let compact = compactText, yieldWidth > 0 {
            return leadText(full: full, compact: compact, room: room)
        }
        return hostLabel.attributedText
    }

    /// Tells the label which end of its text is the host (`HostLabel.hostLength`): the part it
    /// may draw smaller and fade at its head when the room is short. The host's own length; a
    /// private search's or a hostless address's whole text; nil for the placeholder and a search
    /// outside private, which the label cuts as any label does.
    private func updateHostFade() {
        let length: Int?
        if let parts = hostParts {
            length = ((usesSiteAlone ? parts.site : parts.whole) as NSString).length
        } else if lead == nil {
            length = privateUnmarked?.length
        } else {
            length = nil
        }
        if hostLabel.hostLength != length { hostLabel.hostLength = length }
    }

    /// The phone bar's narrow pill: a private page keeps its mark and the word Private whole and
    /// cuts the host at its head ("…per.apple.com"), so the end of the address, the part that
    /// names the site, stays (docs/research/phone-bar.md, design review round 1). A page that is
    /// not secure keeps "Not Secure —" while all of it fits; otherwise the warning becomes its
    /// symbol (`compact`, "⚠ host"), which stays whole ahead of the cut, as Private does. Before
    /// 2026-12-01 such a page was left to the label's own middle cut: "Priva….1.nip.io".
    private func fitPrivateHost(_ whole: NSAttributedString, compact: NSAttributedString?) {
        let room = hostRoom
        // Fitted once per text and width: layout passes in between reuse the answer (and the
        // same attachment, so the label sees an equal text and does not lay out again).
        if let fit = privateFit, fit.room == room, fit.font == hostLabel.font, fit.plain.isEqual(to: whole) {
            if hostLabel.attributedText != fit.result { hostLabel.attributedText = fit.result }
            updateHostFade()
            return
        }
        let wanted = privateHostText(whole, compact: compact, room: room)
        privateFit = (whole, room, hostLabel.font, wanted)
        if hostLabel.attributedText != wanted { hostLabel.attributedText = wanted }
        updateHostFade()
    }

    /// The private page's text for `room` (`fitPrivateHost`), measured, without touching the label.
    private func privateHostText(_ whole: NSAttributedString, compact: NSAttributedString?, room: CGFloat) -> NSAttributedString {
        let font = hostLabel.font as Any
        func width(_ text: NSAttributedString) -> CGFloat {
            let measured = NSMutableAttributedString(attributedString: text)
            measured.enumerateAttribute(.font, in: NSRange(location: 0, length: measured.length)) { value, range, _ in
                if value == nil { measured.addAttribute(.font, value: font, range: range) }
            }
            return ceil(measured.size().width)
        }
        // "Not Secure —" in words only while all of it fits beside the word Private.
        if compact != nil {
            let wholeMarked = Self.privateMarked(whole, onPage: true, style: hostStyle)
            if width(wholeMarked) <= room { return wholeMarked }
        }
        let plain = compact ?? whole
        // The warning's symbol and its space lead the short form and are never cut.
        let keep = compact.map { Self.warningPrefixLength($0) } ?? 0
        // With the word, the host cut at its head; when that leaves fewer than ten of its
        // characters, or when even the shortest cut does not fit beside it, the word gives its
        // room to the host (the mark and the Coal glass still say private; design review, round 3).
        func fitted(_ plain: NSAttributedString, keep: Int, word: Bool) -> (text: NSAttributedString, kept: Int, fits: Bool) {
            let hostLength = plain.length - keep
            let characters = plain.string as NSString
            // Where the kept end starts for a cut of `cut` UTF-16 units: whole characters only,
            // never half an emoji or a letter without its accent. The last character stays whole
            // too, even where nothing more fits.
            func end(cut: Int) -> Int {
                guard cut > 0, cut <= hostLength else { return keep }
                let last = characters.rangeOfComposedCharacterSequence(at: keep + cut - 1)
                return max(keep, NSMaxRange(last) < plain.length ? NSMaxRange(last) : last.location)
            }
            func text(end: Int) -> NSAttributedString {
                guard end > keep else { return Self.privateMarked(plain, onPage: word, style: hostStyle) }
                let rest = NSMutableAttributedString(attributedString: plain.attributedSubstring(from: NSRange(location: end, length: plain.length - end)))
                rest.insert(NSAttributedString(string: "…", attributes: rest.attributes(at: 0, effectiveRange: nil)), at: 0)
                if keep > 0 { rest.insert(plain.attributedSubstring(from: NSRange(location: 0, length: keep)), at: 0) }
                return Self.privateMarked(rest, onPage: word, style: hostStyle)
            }
            func fit(end: Int) -> (text: NSAttributedString, kept: Int, fits: Bool) {
                let shown = text(end: end)
                return (shown, characters.substring(from: end).count, width(shown) <= room)
            }
            let whole = fit(end: keep)
            // The smallest cut that fits (a longer cut is never wider), found by halving: a long
            // private search query is a few measurements, not one per character.
            var low = 0, high = max(0, hostLength - 4)
            guard !whole.fits, high > 0 else { return whole }
            while low < high {
                let middle = (low + high) / 2
                if width(text(end: end(cut: middle))) > room { low = middle + 1 } else { high = middle }
            }
            // How much of the host a cut would keep decides what gives way (the word, the
            // warning); the text itself stays whole, and the label fades the host's head.
            let cut = fit(end: end(cut: low))
            return (whole.text, cut.kept, cut.fits)
        }
        // The host's characters as people count them (composed: an emoji, a letter with its accent).
        let hostCharacters = (plain.string as NSString).substring(from: keep).count
        let floor = min(FixedChoices.privatePillKeepsHostCharacters, hostCharacters)
        // A site's own name is never cut for the word: "Private" goes first (`showsSiteExactly`).
        let enough = showsSiteExactly ? hostCharacters : floor
        var result = fitted(plain, keep: keep, word: true)
        if !result.fits || result.kept < enough {
            result = fitted(plain, keep: keep, word: false)
        }
        // A private page that is not secure, on a pill so narrow the host would still be cut below
        // ten characters (the SE's phone bar since the bar's Messages button): the warning's
        // symbol gives its room to the host, which says where the user is. Not Secure stays in
        // the page sheet's address row; a pill that is not private
        // never drops it (docs/decisions.md, "The SE's phone bar"; the lead's call, 2026-12-07).
        // Nor does one in a top bar (`keepsWarning`).
        if !keepsWarning, result.kept < floor, keep > 0, privateLeadIsNotSecure, let host = privateHostOnly {
            let bare = fitted(host, keep: 0, word: false)
            if bare.kept > result.kept { result = bare }
        }
        return result.text
    }

    /// The length of the short warning's lead ("⚠ "): its symbol and the space after it.
    static func warningPrefixLength(_ compact: NSAttributedString) -> Int {
        let space = (compact.string as NSString).range(of: " ")
        return space.location == NSNotFound ? 0 : NSMaxRange(space)
    }

    /// The length of a short lead's start that is never cut: everything up to and including the
    /// lead's symbol and the space after it ("⚠ ", or "✋ Private ⚠ " on a private page).
    static func leadPrefixLength(_ compact: NSAttributedString) -> Int {
        let string = compact.string as NSString
        let symbol = string.range(of: "\u{FFFC}", options: .backwards)
        guard symbol.location != NSNotFound else { return 0 }
        return min(string.length, NSMaxRange(symbol) + 1)
    }

    /// The last lead fit (`fitHostText`): the full text, the room, and the answer.
    private var leadFit: (full: NSAttributedString, room: CGFloat, font: UIFont?, result: NSAttributedString)?

    /// The last private fit (`fitPrivateHost`): what was fitted, into which room, and the answer.
    private var privateFit: (plain: NSAttributedString, room: CGFloat, font: UIFont?, result: NSAttributedString)?

    /// The top bar's pill, which a side pane or a sidebar can make narrow: there a warning that
    /// does not fit becomes its symbol (`fitHostText`). The bottom pill keeps the words.
    var shortensWarning = false {
        didSet { if shortensWarning != oldValue { fitHostText() } }
    }

    // MARK: Messages and Site Comments

    /// The leading glyphs, from the capsule's leading end toward the host: Messages (only while
    /// something is unread), Site Comments (on a page with a thread), then Page Appearance, all
    /// opposite Reload (owner, 2026-12-07, build 2612070846). Messages takes the end: it is about
    /// the app, not the page, so it stands apart from the page's own two, and its coming and going
    /// slides them by one place without changing their order. Each is sized and weighted as Reload,
    /// in the ink. Made the first time it shows.
    var onMessages: () -> Void = {}
    private(set) var messagesFace = PillMessagesFace.hidden
    private(set) var messagesUnread = MessagesUnread.none
    private(set) var messagesButton: UIButton?
    private var messagesDot: UnreadDot?

    /// The glyph has its place: shown or selected, the field closed, and room for it. The bar's
    /// collapse only fades it (`messagesShown`), so a scroll never moves the host.
    private var messagesPlaced: Bool { messagesFace != .hidden && !isEditing && !messagesYields }
    /// A pill too narrow for the host's shortest form beside the glyphs and Reload: Messages gives
    /// the host its room first, after Page Appearance has (`leadingYields`). It stays a tap away on
    /// the start screen, in the page sheet's chip and the pane's segment, and More keeps its dot.
    private var messagesYields = false
    /// It shows: placed, and the bar resting (gone by a third of the collapse, with Reload).
    private var messagesShown: Bool { messagesPlaced && reloadFade == 1 }

    /// Site Comments' glyph (`ControlRules.pillComments`): `text.bubble`, the page sheet's row's
    /// symbol. A tap opens the page's thread. No count: Site Comments shows none anywhere.
    var onComments: () -> Void = {}
    private(set) var commentsWanted = false
    private(set) var commentsButton: UIButton?
    private var commentsLeading: NSLayoutConstraint?
    private var commentsYields = false
    private var commentsPlaced: Bool { commentsWanted && !isEditing && !commentsYields }
    private var commentsShown: Bool { commentsPlaced && reloadFade == 1 }

    /// The package glyph on a carrier's tracking page (`ControlRules.pillPackage`, packages-from-page):
    /// `shippingbox` while the page's code is not in Packages (a tap opens Add Package with it),
    /// `shippingbox.fill` once it is (a tap opens that package). Right after Site Comments, toward
    /// the host: both are about the page on screen.
    var onPackage: () -> Void = {}
    private(set) var packageFace = PagePackageFace.hidden
    private(set) var packageButton: UIButton?
    private var packageLeading: NSLayoutConstraint?
    private var packageYields = false
    private var packagePlaced: Bool { packageFace != .hidden && !isEditing && !packageYields }
    private var packageShown: Bool { packagePlaced && reloadFade == 1 }
    /// What VoiceOver says the page's package is: its carrier, or its saved name.
    private var packageValue: String?

    /// The room Messages, Listen, Site Comments and the package keep at the leading end beside the
    /// 2 pt inset: a 44 pt target each.
    private var leadingReserve: CGFloat {
        (messagesPlaced && messagesButton != nil ? Metrics.tapTarget : 0) + (commentsPlaced && commentsButton != nil ? Metrics.tapTarget : 0)
            + (listenPlaced && listenButton != nil ? Metrics.tapTarget : 0) + (packagePlaced && packageButton != nil ? Metrics.tapTarget : 0)
    }

    /// Which of the two give the host their room, by measured width: the host's shortest form (cut
    /// at its head, or a lead word as its symbol) against the room the glyphs and Reload leave.
    /// With room for one only, Site Comments keeps it (the owner's "always there"): a bubble that
    /// turned into another bubble in the same spot read as "this site has new comments", the very
    /// confusion the owner raised (design review). The unread shows on More's dot meanwhile.
    /// The package glyph yields after Messages and before Site Comments (packages-from-page): More's
    /// Save Package keeps the page's code, and Site Comments is the owner's "always there".
    private var leadingYields: (messages: Bool, comments: Bool, package: Bool) {
        let wantsMessages = messagesFace != .hidden && !isEditing
        let wantsComments = commentsWanted && !isEditing
        let wantsPackage = packageFace != .hidden && !isEditing
        guard wantsMessages || wantsComments || wantsPackage, yieldWidth > 0, let width = shortestWidth else { return (false, false, false) }
        // Page Appearance yields first on the phone bar (`appearanceShouldYield`); elsewhere (the top
        // bar's pill beside a side pane) it never does, so its room is counted here.
        let appearance = darkPagesIndicator != .hidden && !isEditing && !fitsNarrowRow ? 1 : 0
        // Listen never yields: it is the one way to the voice in Plain while it reads.
        let listen = listenPlaced && listenButton != nil ? 1 : 0
        func fits(_ glyphs: Int) -> Bool {
            width <= yieldWidth - (Spacing.xxs + CGFloat(glyphs + appearance + listen) * Metrics.tapTarget) + hostTrailing.constant
        }
        // In the order they give way: Messages, the package, Site Comments, each only while the
        // ones still placed do not fit.
        let order = [wantsMessages, wantsPackage, wantsComments]
        var placed = order.filter { $0 }.count
        var yields = [false, false, false]
        for index in order.indices where order[index] {
            if fits(placed) { break }
            yields[index] = true
            placed -= 1
        }
        return (yields[0], yields[2], yields[1])
    }

    /// The glyph's face and the unread count, from the shell's rules and Messages' count. Only a
    /// change touches the views. Its arrival and departure are a fade in place, the glyphs after it
    /// sliding by one place on `Motion.content` (Reduce Motion: a crossfade).
    func setMessages(_ face: PillMessagesFace, unread: MessagesUnread) {
        guard face != messagesFace || unread != messagesUnread else { return }
        let placeChanged = (face == .hidden) != (messagesFace == .hidden)
        let faceChanged = face != messagesFace
        messagesFace = face
        messagesUnread = unread
        if face != .hidden, messagesButton == nil { makeMessagesButton() }
        if let messagesButton {
            if faceChanged { applyMessagesLook(messagesButton) }
            messagesButton.accessibilityValue = unread.spoken
            messagesButton.accessibilityTraits = face == .selected ? [.button, .selected] : .button
            // Selected, Messages is on screen beside the page: its list carries the unread. The dot
            // arriving with the glyph rides its fade in; leaving, it stays and fades out with it.
            if face != .hidden { messagesDot?.setShown(unread.showsDot && face != .selected, animated: !placeChanged) }
        }
        if placeChanged { updateLeadingGlyphs(animated: true) }
        updateAccessibilityElements()
    }

    /// Site Comments' glyph shows on this page (`ControlRules.pillComments`). It fades in or out in
    /// place; Page Appearance after it slides by one place.
    func setComments(_ shown: Bool) {
        guard shown != commentsWanted else { return }
        commentsWanted = shown
        if shown, commentsButton == nil { makeCommentsButton() }
        updateLeadingGlyphs(animated: true)
    }

    /// The package glyph's face on this page (`ControlRules.pillPackage`) and what VoiceOver says
    /// it holds (`value`: the carrier, or the saved name). Arriving or leaving, it fades in place
    /// while Page Appearance after it slides by one place (`Motion.content`); unsaved to saved,
    /// the symbol crossfades in place (`Motion.quick`). Reduce Motion: a crossfade.
    func setPackage(_ face: PagePackageFace, value: String?) {
        if face != .hidden, packageButton == nil { makePackageButton() }
        packageValue = value
        packageButton?.accessibilityValue = value
        guard face != packageFace else { return }
        let placeChanged = (face == .hidden) != (packageFace == .hidden)
        packageFace = face
        if let packageButton, face != .hidden {
            if !placeChanged, window != nil {
                Motion.crossfade(packageButton) { self.applyPackageLook(packageButton) }
            } else {
                applyPackageLook(packageButton)
            }
        }
        if placeChanged { updateLeadingGlyphs(animated: true) }
        updateAccessibilityElements()
    }

    /// Messages' and Site Comments' alphas at once: the collapse fades them with Reload, the field
    /// takes them away. Touches only at rest: a tap on a collapsing pill brings the bar back.
    private func applyGlyphFades() {
        for (button, placed) in [
            (messagesButton, messagesPlaced), (listenButton, listenPlaced), (commentsButton, commentsPlaced), (packageButton, packagePlaced),
        ] {
            guard let button else { continue }
            let alpha = placed ? reloadFade : 0
            if button.alpha != alpha { button.alpha = alpha }
            let interactive = alpha == 1
            if button.isUserInteractionEnabled != interactive { button.isUserInteractionEnabled = interactive }
        }
        // Page Appearance, placed (`updateLeadingGlyphs` shows it, and owns its fade in and out
        // at rest), fades with them while the bar collapses and comes back with the bar, however
        // it comes back (a snap, a Reduce Motion reveal, a bar put back in one step), even when
        // it was placed while the bar was collapsed.
        if showsDarkPages, !darkPagesButton.isHidden, darkPagesButton.alpha != reloadFade { darkPagesButton.alpha = reloadFade }
        let darkPagesInteractive = showsDarkPages && reloadFade == 1
        if darkPagesButton.isUserInteractionEnabled != darkPagesInteractive { darkPagesButton.isUserInteractionEnabled = darkPagesInteractive }
    }

    /// Page Appearance shows for VoiceOver: placed, and whole (a tap reaches it only then).
    private var darkPagesShown: Bool { showsDarkPages && reloadFade == 1 }

    /// Bubbles in the ink (Coal: the private glyph's light), as Reload; selected, filled in the
    /// accent (Coal's ink), as the side pane's chosen segment is the section on screen.
    private func applyMessagesLook(_ button: UIButton) {
        let selected = messagesFace == .selected
        let color: UIColor = selected ? (isPrivateTint ? Palette.privateAccent : Palette.accentOnGlass) : reloadTint
        button.configuration?.image = UIImage(glyph: selected ? .messagesShown : .messages)
        LargeContent.set(button, title: String(localized: "Messages"), image: button.configuration?.image)
        button.configuration?.baseForegroundColor = color
        button.configuration?.imageColorTransformer = isPrivateTint || selected ? UIConfigurationColorTransformer { _ in color } : nil
    }

    /// A leading glyph's button, sized and weighted as Reload, at the capsule's leading end until
    /// `updateLeadingGlyphs` places it.
    private func makeLeadingGlyph(_ button: UIButton, label: String, identifier: String, action: @escaping () -> Void) -> NSLayoutConstraint {
        button.maximumContentSizeCategory = .extraExtraExtraLarge
        button.translatesAutoresizingMaskIntoConstraints = false
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        // The glyph's image is set with its face (`applyMessagesLook`, `makeCommentsButton`).
        LargeContent.show(button, title: label, image: button.configuration?.image)
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        Pointer.highlight(button, .circle)
        button.alpha = 0
        button.isUserInteractionEnabled = false
        glass.contentView.addSubview(button)
        let leading = button.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: Spacing.xxs)
        NSLayoutConstraint.activate([
            leading,
            button.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
        ])
        return leading
    }

    private func makeMessagesButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: isSkinny)
        configuration.contentInsets = .zero
        let button = GlyphDotButton(configuration: configuration)
        button.configurationUpdateHandler = { [weak self] button in self.map { $0.applyMessagesLook(button) } }
        // Always at the end: the glyph is first.
        _ = makeLeadingGlyph(button, label: String(localized: "Messages"), identifier: "pill.messages") { [weak self] in self?.onMessages() }
        let dot = UnreadDot(diameter: CGFloat(FixedChoices.messagesDotDiameter))
        messagesDot = dot
        // Over the glass's content, not inside the button (`GlyphDotButton`).
        button.setDot(dot, host: glass.contentView)
        messagesButton = button
        applyMessagesLook(button)
    }

    private func makeCommentsButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: isSkinny)
        configuration.contentInsets = .zero
        configuration.image = UIImage(glyph: .siteComments)
        let button = UIButton(configuration: configuration)
        button.configurationUpdateHandler = { [weak self] button in self.map { $0.applyCommentsTint(button) } }
        commentsLeading = makeLeadingGlyph(
            button, label: String(localized: "Site Comments"), identifier: "pill.comments"
        ) { [weak self] in self?.onComments() }
        button.accessibilityHint = String(localized: "Opens the comments on this site.")
        commentsButton = button
        applyCommentsTint(button)
    }

    /// The ink, as Reload; on Coal, fixed in every state.
    private func applyCommentsTint(_ button: UIButton) {
        let color = reloadTint
        button.configuration?.baseForegroundColor = color
        button.configuration?.imageColorTransformer = isPrivateTint ? UIConfigurationColorTransformer { _ in color } : nil
    }

    private func makePackageButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: isSkinny)
        configuration.contentInsets = .zero
        configuration.image = UIImage(systemName: Self.packageSymbol(.unsaved))
        let button = UIButton(configuration: configuration)
        button.configurationUpdateHandler = { [weak self] button in self.map { $0.applyPackageLook(button) } }
        packageLeading = makeLeadingGlyph(
            button, label: String(localized: "Add Package"), identifier: "pill.package"
        ) { [weak self] in self?.onPackage() }
        packageButton = button
        applyPackageLook(button)
    }

    static func packageSymbol(_ face: PagePackageFace) -> String {
        face == .saved ? "shippingbox.fill" : "shippingbox"
    }

    /// Outline in the ink while the code is not saved (an action, as Site Comments); filled in the
    /// accent once saved (Coal's ink), the state the save left, as Messages' selected glyph
    /// and the chat strip's saved glyph are. VoiceOver names the action or the state.
    private func applyPackageLook(_ button: UIButton) {
        // Leaving, it keeps the face it had (a saved box fades as a saved box).
        guard packageFace != .hidden else { return }
        let saved = packageFace == .saved
        let color: UIColor = saved ? (isPrivateTint ? Palette.privateAccent : Palette.accentOnGlass) : reloadTint
        button.configuration?.baseForegroundColor = color
        button.configuration?.imageColorTransformer = isPrivateTint || saved ? UIConfigurationColorTransformer { _ in color } : nil
        let image = UIImage(systemName: Self.packageSymbol(packageFace))
        if button.configuration?.image != image { button.configuration?.image = image }
        let label = saved ? String(localized: "Package Saved") : String(localized: "Add Package")
        button.accessibilityLabel = label
        button.accessibilityHint = saved
            ? String(localized: "Opens it in Packages.") : String(localized: "Saves this page's tracking number to Packages.")
        button.accessibilityTraits = saved ? [.button, .selected] : .button
        button.accessibilityValue = packageValue
        LargeContent.set(button, title: label, image: image)
    }

    // MARK: Listen to Page

    /// The Listen glyph (`ControlRules.pillListen`): `headphones`, the page sheet's row's symbol,
    /// in the accent while the voice reads (Coal's ink) and in the ink while it is paused. A
    /// tap opens the controls (the shell's menu: Previous Paragraph, Pause or Play, Next Paragraph, Speed, Stop
    /// Listening). After Messages, before the page's own glyphs: it is about what the app is doing
    /// now, and it never yields its room (the voice must always be in reach).
    private(set) var listenFace = ListenFace.off
    private(set) var listenButton: UIButton?
    private var listenLeading: NSLayoutConstraint?
    private var listenPlaced: Bool { listenFace != .off && !isEditing }
    private var listenShown: Bool { listenPlaced && reloadFade == 1 }

    /// Shows the glyph in `face`, with `menu` for its tap, or takes it away. Arriving or leaving
    /// it fades in place and the glyphs after it slide by one place (`Motion.content`); a change
    /// of face crossfades its tint (`Motion.quick`). Reduce Motion: a crossfade.
    func setListen(_ face: ListenFace, menu: UIMenu?) {
        if face != .off, listenButton == nil { makeListenButton() }
        listenButton?.menu = menu
        guard face != listenFace else { return }
        let placeChanged = (face == .off) != (listenFace == .off)
        listenFace = face
        if let listenButton, face != .off {
            listenButton.accessibilityValue = face == .paused ? String(localized: "Paused") : String(localized: "Playing")
            if !placeChanged, window != nil {
                Motion.crossfade(listenButton) { self.applyListenTint(listenButton) }
            } else {
                applyListenTint(listenButton)
            }
        }
        if placeChanged { updateLeadingGlyphs(animated: true) }
        updateAccessibilityElements()
    }

    private func makeListenButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: isSkinny)
        configuration.contentInsets = .zero
        configuration.image = UIImage(glyph: .listen)
        let button = MenuReportingButton(configuration: configuration)
        button.showsMenuAsPrimaryAction = true
        button.preferredMenuElementOrder = .fixed
        button.configurationUpdateHandler = { [weak self] button in self.map { $0.applyListenTint(button) } }
        listenLeading = makeLeadingGlyph(button, label: String(localized: "Listen to Page"), identifier: "pill.listen") {}
        button.accessibilityHint = String(localized: "Shows Pause, Previous and Next Paragraph, and Speed.")
        listenButton = button
        applyListenTint(button)
    }

    /// Accent while it reads (Coal's ink: the private chrome's one light), the ink
    /// while paused, as Page Appearance's glyph is in the accent while Plain changes the page.
    private func applyListenTint(_ button: UIButton) {
        // Leaving, it keeps the face it had (a playing disc fades as a disc, not as paused).
        guard listenFace != .off else { return }
        let color: UIColor = listenFace == .playing ? (isPrivateTint ? Palette.privateAccent : Palette.accentOnGlass) : reloadTint
        button.configuration?.baseForegroundColor = color
        button.configuration?.imageColorTransformer = isPrivateTint || listenFace == .playing ? UIConfigurationColorTransformer { _ in color } : nil
        // Shape says the state too: a filled disc while it speaks, the bare headphones paused.
        let glyph: Glyph = listenFace == .playing ? .listenPlaying : .listen
        if button.configuration?.image != UIImage(glyph: glyph) { button.configuration?.image = UIImage(glyph: glyph) }
        // The large content viewer names the state the glyph shows (its tap opens the controls,
        // so an action's name would promise what the tap does not do).
        let state = listenFace == .playing ? String(localized: "Playing") : String(localized: "Paused")
        LargeContent.set(button, title: state, image: button.configuration?.image)
    }

    // MARK: Dark Pages indicator

    /// Shows the page appearance control with the glyph of what the page shows, or takes it away
    /// (the state rules' answer, `ControlRules.pageAppearanceIndicator`); `isOwn` says whether it
    /// is this site's own choice or the default, for VoiceOver; `menu` is what a tap opens. It
    /// fades; nothing else moves unless the host was long enough to run under it.
    func setPageAppearance(_ indicator: PageAppearanceIndicator, isOwn: Bool, menu: UIMenu?, animated: Bool) {
        darkPagesButton.menu = menu
        if case .shown(let appearance) = indicator {
            let symbol = switch appearance {
            case .dark: "moon.fill"
            case .light: "sun.max.fill"
            case .off: "circle.slash"
            }
            darkPagesButton.configuration?.image = UIImage(systemName: symbol)
            LargeContent.set(darkPagesButton, title: String(localized: "Page Appearance"), image: UIImage(systemName: symbol))
            applyPageAppearanceTint(appearance)
            let shown = Self.title(appearance)
            darkPagesButton.accessibilityValue = isOwn
                ? String(localized: "\(shown), this site", comment: "VoiceOver: the page appearance (Dark, Light or Off), chosen for this site")
                : String(localized: "\(shown), all sites", comment: "VoiceOver: the page appearance (Dark, Light or Off), the choice for all sites")
            darkPagesButton.accessibilityHint = String(localized: "Shows Dark, Light and Off for this site.")
        }
        guard indicator != darkPagesIndicator else { return }
        darkPagesIndicator = indicator
        updateLeadingGlyphs(animated: animated)
    }

    /// The glyph's colour: the ink for Off; while Plain changes the page, Lagoon on Paper glass
    /// and Coal's ink (a private tab), the private chrome's one light, never Lagoon's
    /// blue on it.
    private func applyPageAppearanceTint(_ appearance: PageAppearance) {
        darkPagesButton.configuration?.baseForegroundColor = appearance == .off
            ? Palette.textPrimary : (isPrivateTint ? Palette.privateAccent : Palette.accentOnGlass)
    }

    static func title(_ appearance: PageAppearance) -> String {
        switch appearance {
        case .dark: String(localized: "Dark")
        case .light: String(localized: "Light")
        case .off: String(localized: "Off")
        }
    }

    /// The indicator is placed: it applies and no bar swipe is moving. The bar's collapse fades it
    /// with Reload (`setCollapse`) rather than taking it away, so the host keeps its place and its
    /// text while the bar moves.
    private var showsDarkPages: Bool {
        darkPagesIndicator != .hidden && !isEditing && !isSlidingHost && !appearanceYields
    }

    /// The phone bar's narrow pill: the Page Appearance glyph gives its room to the host only when
    /// not even the host cut at its head to `FixedChoices.privatePillKeepsHostCharacters` fits
    /// beside it (`shortestKept`), by measured width (docs/research/phone-bar.md, design review
    /// round 2; steadier since 2026-11-29). Site Settings and the page sheet keep the control.
    private var appearanceYields = false

    /// A new width or text: the glyphs that yield to the host may change (at once, with the width).
    private func updateAppearanceYield() {
        updateReloadYield()
        let yields = leadingYields
        guard yields.messages != messagesYields || yields.comments != commentsYields || yields.package != packageYields
            || appearanceShouldYield != appearanceYields
        else { return }
        updateLeadingGlyphs(animated: false)
    }

    private var appearanceShouldYield: Bool {
        // What would show beside the glyph: a warning there is already its symbol (`fitHostText`),
        // so "Not Secure" in words never costs the page its glyph.
        guard fitsNarrowRow, darkPagesIndicator != .hidden, yieldWidth > 0, let width = shortestWidth else { return false }
        let room = yieldWidth - (Spacing.xxs + Metrics.tapTarget) - leadingReserve + hostTrailing.constant
        return width > room
    }

    /// `text` cut at its head to its last `FixedChoices.privatePillKeepsHostCharacters` whole
    /// characters behind an ellipsis, the way the label truncates it; whole when that is no
    /// shorter.
    /// The first `keep` characters (a warning's symbol and its space) stay whole ahead of the cut.
    static func headCut(_ text: NSAttributedString, keeping keep: Int = 0) -> NSAttributedString {
        let string = text.string as NSString
        var start = string.length
        for _ in 0..<FixedChoices.privatePillKeepsHostCharacters {
            guard start > keep else { return text }
            start = string.rangeOfComposedCharacterSequence(at: start - 1).location
        }
        guard start > keep + 1 else { return text }
        let rest = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: start, length: string.length - start)))
        rest.insert(NSAttributedString(string: "…", attributes: rest.attributes(at: 0, effectiveRange: nil)), at: 0)
        if keep > 0 { rest.insert(text.attributedSubstring(from: NSRange(location: 0, length: keep)), at: 0) }
        return rest
    }

    /// The host's shortest form's width, which the glyphs measure their room against: measured
    /// once per text and font, so layout passes (a collapse's every frame) reuse it.
    private var shortestWidth: CGFloat? {
        guard let text = shortestKept ?? compactText ?? restingText else { return nil }
        if let last = shortestMeasured, last.text === text, last.font == hostLabel.font { return last.width }
        let width = Self.width(of: text, font: hostLabel.font)
        shortestMeasured = (text, hostLabel.font, width)
        return width
    }
    private var shortestMeasured: (text: NSAttributedString, font: UIFont?, width: CGFloat)?

    private static func width(of text: NSAttributedString, font: UIFont?) -> CGFloat {
        let measured = NSMutableAttributedString(attributedString: text)
        measured.enumerateAttribute(.font, in: NSRange(location: 0, length: measured.length)) { value, range, _ in
            if value == nil, let font { measured.addAttribute(.font, value: font, range: range) }
        }
        return ceil(measured.size().width)
    }

    /// Places the leading glyphs (Messages, Site Comments, Page Appearance, in that order from the
    /// capsule's end) and the host's clearance, and fades each in or out. A glyph arriving is put
    /// in its place first and fades in there; one leaving fades where it is; one that stays and
    /// moves slides on `Motion.content`, the host with it where it was pushed (a short host stays
    /// centred and never moves). Reduce Motion: the change is a crossfade.
    private func updateLeadingGlyphs(animated: Bool) {
        // Reload decides first: it gives its room before any leading glyph does.
        let reloadMoved = updateReloadYield(animated: animated)
        let yields = leadingYields
        messagesYields = yields.messages
        commentsYields = yields.comments
        packageYields = yields.package
        appearanceYields = appearanceShouldYield
        let shows = showsDarkPages
        let messages = messagesPlaced && messagesButton != nil
        let listen = listenPlaced && listenButton != nil
        let comments = commentsPlaced && commentsButton != nil
        let package = packagePlaced && packageButton != nil
        let listenX = Spacing.xxs + (messages ? Metrics.tapTarget : 0)
        let commentsX = listenX + (listen ? Metrics.tapTarget : 0)
        let packageX = commentsX + (comments ? Metrics.tapTarget : 0)
        let appearanceX = packageX + (package ? Metrics.tapTarget : 0)
        let edge = appearanceX + (shows ? Metrics.tapTarget : 0)
        let anyGlyph = messages || listen || comments || package || shows
        // Arriving: in place before the fade (nothing slides in from a stale spot, or grows from a
        // new button's first frame).
        var placedArrivals = false
        if messages, messagesButton?.alpha == 0 { placedArrivals = true }
        if listen, let listenLeading, listenButton?.alpha == 0 {
            listenLeading.constant = listenX
            placedArrivals = true
        }
        if comments, let commentsLeading, commentsButton?.alpha == 0 {
            commentsLeading.constant = commentsX
            placedArrivals = true
        }
        if package, let packageLeading, packageButton?.alpha == 0 {
            packageLeading.constant = packageX
            placedArrivals = true
        }
        if shows, darkPagesButton.alpha == 0 {
            darkPagesLeading.constant = appearanceX
            placedArrivals = true
        }
        if placedArrivals { UIView.performWithoutAnimation { glass.contentView.layoutIfNeeded() } }
        // Staying: slide to the new place. Leaving: keep the place and fade.
        var moves = reloadMoved
        if listen, let listenLeading, listenLeading.constant != listenX {
            listenLeading.constant = listenX
            moves = true
        }
        if comments, let commentsLeading, commentsLeading.constant != commentsX {
            commentsLeading.constant = commentsX
            moves = true
        }
        if package, let packageLeading, packageLeading.constant != packageX {
            packageLeading.constant = packageX
            moves = true
        }
        if shows, darkPagesLeading.constant != appearanceX {
            darkPagesLeading.constant = appearanceX
            moves = true
        }
        let clearance = anyGlyph ? edge : Spacing.xxs
        // The name on its way out stays where it stood (`willOpen`).
        if leavingHostRoom == nil, hostClearsGlyphs.isActive != anyGlyph || hostClearsGlyphs.constant != clearance {
            hostClearsGlyphs.constant = clearance
            hostClearsGlyphs.isActive = anyGlyph
            moves = true
        }
        // The host's room changed: a lead word may need its short form, or may have room again.
        fitHostText()
        updateAccessibilityElements()
        let fades = [(messagesButton, messages), (listenButton, listen), (commentsButton, comments), (packageButton, package)].contains { button, placed in
            button.map { $0.alpha != (placed ? reloadFade : 0) } ?? false
        } || darkPagesButton.alpha != (shows ? reloadFade : 0)
        // Nothing to move when the glyphs and the host's room are already as wanted (every focus,
        // and the launch's, on a page without them): no forced layout of the pill then, which on
        // the launch's first frame cost a whole extra pass (docs/decisions.md, "Launch: the
        // first-frame trims"). A fade still running keeps its own completion.
        guard moves || fades else { return }
        // Touches follow the answer at once: a glyph on its way out takes none.
        for (button, placed) in [(messagesButton, messages), (listenButton, listen), (commentsButton, comments), (packageButton, package)] {
            guard let button else { continue }
            let interactive = placed && reloadFade == 1
            if button.isUserInteractionEnabled != interactive { button.isUserInteractionEnabled = interactive }
        }
        let changes = {
            self.applyGlyphFades()
            self.darkPagesButton.alpha = shows ? self.reloadFade : 0
            self.glass.contentView.layoutIfNeeded()
        }
        if shows { darkPagesButton.isHidden = false }
        let finish: () -> Void = { [weak self] in
            guard let self, !self.showsDarkPages else { return }
            self.darkPagesButton.isHidden = true
        }
        guard animated, window != nil, UIView.areAnimationsEnabled, !isEditing else {
            UIView.performWithoutAnimation(changes)
            finish()
            return
        }
        if moves {
            Motion.animate(Motion.content, crossfading: glass.contentView, changes: changes, completion: Motion.ensured(Motion.contentSpring, finish))
        } else {
            // A fade in place (one glyph taking another's spot): under Reduce Motion a crossfade too.
            Motion.animate(Motion.quick, crossfading: glass.contentView, changes: changes, completion: Motion.ensured(Motion.quickSpring, finish))
        }
    }

    /// Resting, the pill is one "Address" button for VoiceOver; with the indicator or Reload
    /// showing, those and a stand-in for that button (same name, value, hint, actions and
    /// identifier) side by side; editing, the field inside is reachable.
    private func updateAccessibilityElements() {
        // The stand-in carries the "addressPill" identifier while it stands in, so there is one
        // address button, never two.
        if isEditing {
            isAccessibilityElement = false
            accessibilityElements = nil
            accessibilityIdentifier = Self.identifier
        } else if darkPagesShown || reloadShown || messagesShown || listenShown || commentsShown || packageShown {
            // Messages, Listen, Site Comments, the package, Page Appearance, the address, then
            // Reload or Stop: left to right.
            isAccessibilityElement = false
            var elements: [Any] = []
            if messagesShown, let messagesButton { elements.append(messagesButton) }
            if listenShown, let listenButton { elements.append(listenButton) }
            if commentsShown, let commentsButton { elements.append(commentsButton) }
            if packageShown, let packageButton { elements.append(packageButton) }
            if darkPagesShown { elements.append(darkPagesButton) }
            elements.append(addressElement)
            if reloadShown, let reloadButton { elements.append(reloadButton) }
            accessibilityElements = elements
            accessibilityIdentifier = Self.groupIdentifier
        } else {
            accessibilityElements = nil
            isAccessibilityElement = true
            accessibilityIdentifier = Self.identifier
        }
    }

    /// A tap from VoiceOver on the stand-in.
    fileprivate func activateFromAccessibility() {
        guard !isEditing else { return }
        onTap()
    }

    private func resolveColors() {
        // Private: one quiet rim of Coal's ink, not the mint-to-Lagoon gradient (design review: the
        // gradient was the one thing on the private chrome closest to a generic look).
        let colors = isPrivateTint ? Palette.privateFocusRim : Palette.focusRim
        rim.colors = colors.map { $0.resolvedColor(with: traitCollection).cgColor }
    }

    /// Shows `url`'s host while resting, or the placeholder when there is no page. A page that is
    /// not secure (http, mixed content, a certificate the user chose to pass) says so before the
    /// host, as Safari does; so does a page in a mode (`setMode`), in the same quiet word.
    func display(url: URL?, notSecure: Bool = false) {
        self.url = url
        self.notSecure = notSecure
        let query = url.flatMap(searchQuery).map(Self.oneLine)
        let showsSearch = query != nil && lead == nil
        if showsSearch != isSearchQuery {
            isSearchQuery = showsSearch
            hostShareKey = nil
            crossoverGeometry = nil
        }
        let parts = Self.hostParts(of: url, query: query, lead: lead)
        hostParts = parts
        wholeHostTexts = hostTexts(url: url, query: query, siteAlone: false)
        siteTexts = parts.map { $0.subdomain.isEmpty ? nil : hostTexts(url: url, query: query, siteAlone: true) } ?? nil
        usesSiteAlone = false
        formChoice = nil
        // The glyphs measure their room against the shortest the host may be: the site alone, and
        // whole when it is a registrable domain (a glyph gives way before a site's name is cut).
        let shortest = siteTexts ?? wholeHostTexts
        func shortestText(cutting: Bool) -> NSAttributedString? {
            func cut(_ text: NSAttributedString, keeping keep: Int = 0) -> NSAttributedString {
                cutting ? Self.headCut(text, keeping: keep) : text
            }
            if let compact = shortest.privateCompactUnmarked {
                // A private page with a lead word: its short form, the host cut behind the symbol.
                return Self.privateMarked(cut(compact, keeping: Self.warningPrefixLength(compact)), onPage: false, style: hostStyle)
            } else if let compact = shortest.compact, shortest.privateUnmarked == nil {
                // A lead word's short form, the host cut behind its symbol: what the Messages glyph
                // and Page Appearance measure their room against, as a plain host's head cut is.
                return cut(compact, keeping: Self.warningPrefixLength(compact))
            }
            return shortest.privateUnmarked.map { Self.privateMarked(cut($0), onPage: false, style: hostStyle) }
                ?? shortest.resting.map { cut($0) }
        }
        shortestWhole = shortestText(cutting: false)
        shortestKept = parts?.isRegistrable == true ? shortestWhole : shortestText(cutting: true)
        let text = wholeHostTexts.resting ?? NSAttributedString()
        hostLabel.attributedText = text
        // A new name: Reload may give its room or take it back, before the glyphs decide.
        updateReloadYield(animated: true)
        updateAppearanceYield()
        // The full text's truncation (`fitHostText` changes it for the short form).
        if hostLabel.lineBreakMode != restingTruncation { hostLabel.lineBreakMode = restingTruncation }
        fitHostText()
        // VoiceOver hears a mode as the pill shows it ("Reader, https://…"), without the private
        // mark's attachment character: the label already says Private.
        let mode = lead == .reader || lead == .translated || lead == .postView ? lead?.word : nil
        // The whole host, whichever form the room chose.
        let shown = text.string.replacingOccurrences(of: "\u{FFFC} ", with: "")
        addressValue = [mode, url?.absoluteString ?? shown].compactMap { $0 }.joined(separator: ", ")
        onDisplay(url, lead, isPrivateTint)
    }

    /// The reader is open, or the page is translated: the pill names the mode in place of the
    /// security word ("Reader — host"), so the page's mode shows where its address does. Called
    /// with each chrome update; only a change draws again.
    func setMode(reader: Bool, translated: Bool, postView: Bool = false) {
        guard reader != isReader || translated != isTranslated || postView != isPostView else { return }
        isReader = reader
        isTranslated = translated
        isPostView = postView
        display(url: url, notSecure: notSecure)
    }

    /// The one lead word for the page on screen (`PillLead`: Private, then Reader or Translated,
    /// then Not Secure). Private draws as its own mark and word ahead of it (`hostText`'s
    /// `isPrivate`), so a private page still says Reader or Not Secure after "Private".
    private var lead: PillLead? {
        PillLead.resolve(isPrivate: false, isReader: isReader, isTranslated: isTranslated, notSecure: notSecure, isPostView: isPostView)
    }

    /// The page's address or its lead changed (the top band's host follows it): the address, the
    /// lead word (`PillLead`, never `.private`) and whether the private mark and word lead.
    var onDisplay: (URL?, PillLead?, Bool) -> Void = { _, _, _ in }

    /// The query a page searches for when it is the search engine's results page (the shell
    /// answers from Settings' engine), so the pill reads what was searched, as Safari's does.
    var searchQuery: (URL) -> String? = { _ in nil }

    /// A search's words on one line, as the pill shows them: a link can search for words with a
    /// line break in them ("%0A"), and the pill's one line would draw the rest below it, cut.
    static func oneLine(_ query: String) -> String {
        query.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// What the resting pill says for `url`: the search on the engine's results page, otherwise
    /// its host without `www.`, after the lead word ("Not Secure —", "Reader —") when there is
    /// one; the placeholder without a page. Private, the private mark and word lead, whatever follows.
    private static func hostText(
        for url: URL?, query: String? = nil, lead: PillLead?, placeholder: String, isPrivate: Bool, style: UIFont.TextStyle,
        siteAlone: Bool = false
    ) -> NSAttributedString {
        let text = hostText(for: url, query: query, lead: lead, placeholder: placeholder, siteAlone: siteAlone)
        guard isPrivate else { return text }
        return privateMarked(text, onPage: url != nil, style: style)
    }

    /// `text` after the private mark (and the word Private on a page), in the dark style's colors, at
    /// the host's text style (`hostStyle`): the compact pill's subheadline, else the body.
    private static func privateMarked(_ text: NSAttributedString, onPage: Bool, style: UIFont.TextStyle) -> NSAttributedString {
        let marked = NSMutableAttributedString(attachment: privateMark(style: style))
        marked.append(NSAttributedString(string: " "))
        // On a page the word says it too (design review: the mark alone asked people to guess).
        // Not over the placeholder: the empty private tab's screen says Private already.
        if onPage {
            // The host's size, semibold (the body's is the headline style).
            marked.append(NSAttributedString(
                string: String(localized: "Private"),
                attributes: [.foregroundColor: Palette.privateAccent, .font: wordFont(style: style)]
            ))
            marked.append(NSAttributedString(string: "  ", attributes: [.foregroundColor: Palette.privateAccent]))
        }
        // The dark style's text colors, fixed: the private glass is always dark, whatever the glass
        // decides from the page behind it.
        let light = NSMutableAttributedString(attributedString: text)
        light.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: light.length)) { value, range, _ in
            if let color = value as? UIColor { light.addAttribute(.foregroundColor, value: color.resolvedColor(with: PrivateLook.traits), range: range) }
        }
        marked.append(light)
        return marked
    }

    /// The text size the host label draws at: the user's, capped where the label is.
    private static var cappedTraits: UITraitCollection {
        let size = UITraitCollection.current.preferredContentSizeCategory
        return UITraitCollection(preferredContentSizeCategory: min(size, .extraExtraExtraLarge))
    }

    /// The word Private: `style`'s size, semibold. Body is the headline style itself.
    private static func wordFont(style: UIFont.TextStyle) -> UIFont {
        if style == .body { return UIFont.preferredFont(forTextStyle: .headline, compatibleWith: cappedTraits) }
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: cappedTraits)
        let descriptor = base.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: descriptor, size: base.pointSize)
    }

    /// The private mark at the pill's text size, in the private accent, centered on the capitals.
    private static func privateMark(style: UIFont.TextStyle) -> NSTextAttachment {
        let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: cappedTraits)
        return sharedAttachment("\(Glyph.privateMark.rawValue) \(font.fontName) \(font.pointSize)") {
            let configuration = UIImage.SymbolConfiguration(font: font, scale: .small)
            guard let symbol = UIImage(symbol: Glyph.privateMark.rawValue, withConfiguration: configuration)?
                .withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal) else { return NSTextAttachment() }
            let attachment = NSTextAttachment(image: symbol)
            attachment.bounds = CGRect(
                x: 0, y: ((font.capHeight - symbol.size.height) / 2).rounded(), width: symbol.size.width, height: symbol.size.height
            )
            return attachment
        }
    }

    /// One attachment per symbol and size, made once: an attachment is equal only to itself, so
    /// two texts that show the same symbol (the resting pill's and the small pill's) are equal
    /// only when they hold the same one, and the small pill's crossover then draws it once
    /// (`hostShare`), never two copies on each other.
    private static func sharedAttachment(_ key: String, make: () -> NSTextAttachment) -> NSTextAttachment {
        if let attachment = attachments[key] { return attachment }
        let attachment = make()
        attachments[key] = attachment
        return attachment
    }
    private static var attachments: [String: NSTextAttachment] = [:]

    #if DEBUG
    static func privateMarkedForTest(_ host: String, onPage: Bool) -> NSAttributedString {
        privateMarked(NSAttributedString(string: host), onPage: onPage, style: .body)
    }
    #endif

    private static func hostText(
        for url: URL?, query: String? = nil, lead: PillLead?, placeholder: String, siteAlone: Bool = false
    ) -> NSAttributedString {
        if let query, lead == nil {
            return NSAttributedString(string: query, attributes: [.foregroundColor: Palette.textPrimary])
        }
        if let url, let host = HostDisplay.host(of: url) {
            let name = hostName(HostDisplay.parts(of: host), siteAlone: siteAlone)
            guard let lead else { return name }
            let text = NSMutableAttributedString(
                string: String(localized: "\(lead.word) — "), attributes: [.foregroundColor: Palette.textSecondary]
            )
            text.append(name)
            return text
        } else if let url {
            return NSAttributedString(string: url.absoluteString, attributes: [.foregroundColor: Palette.textPrimary])
        }
        return NSAttributedString(string: placeholder, attributes: [.foregroundColor: Palette.placeholderInk])
    }

    /// The host as the pill draws it: the site ("apple.com") in the ink, and before it, unless
    /// `siteAlone`, its subdomain ("developer.") in the quiet colour. The site is the part that
    /// says whose page this is, so it is the part that stands out: "apple.com.evil.example" reads
    /// evil.example (docs/decisions.md, "The pill shows the site").
    static func hostName(_ parts: HostParts, siteAlone: Bool) -> NSAttributedString {
        let site = NSAttributedString(string: parts.site, attributes: [.foregroundColor: Palette.textPrimary])
        guard !siteAlone, !parts.subdomain.isEmpty else { return site }
        let name = NSMutableAttributedString(string: parts.subdomain, attributes: [.foregroundColor: Palette.textSecondary])
        name.append(site)
        return name
    }

    /// The host's parts where the pill shows a host: nil for a search (its text is the query), a
    /// page without a host and the placeholder.
    private static func hostParts(of url: URL?, query: String?, lead: PillLead?) -> HostParts? {
        guard query == nil || lead != nil, let host = url.flatMap(HostDisplay.host(of:)) else { return nil }
        return HostDisplay.parts(of: host)
    }

    /// Every text the fits choose between, for one form of the host.
    private struct HostTexts {
        /// What the resting pill says, and its short form (the lead as its symbol).
        var resting: NSAttributedString?
        var compact: NSAttributedString?
        /// A private page's text, and its short form, without the private mark (`fitPrivateHost`).
        var privateUnmarked: NSAttributedString?
        var privateCompactUnmarked: NSAttributedString?
        /// A private page that is not secure: the host alone (`fitPrivateHost`).
        var privateHostOnly: NSAttributedString?
        /// The form's shortest text that still shows this host whole, with the word Private: while
        /// it fits, the host needs no shorter form (`chooseHostForm`).
        var mustFit: NSAttributedString?
    }

    private func hostTexts(url: URL?, query: String?, siteAlone: Bool) -> HostTexts {
        let placeholder = PillWords.placeholder
        var texts = HostTexts()
        texts.resting = Self.hostText(
            for: url, query: query, lead: lead, placeholder: placeholder, isPrivate: isPrivateTint, style: hostStyle, siteAlone: siteAlone
        )
        let compact = Self.compactLeadText(for: url, lead: lead, font: hostLabel.font, onCoal: isPrivateTint, siteAlone: siteAlone)
        if isPrivateTint, url != nil {
            texts.privateUnmarked = Self.hostText(for: url, query: query, lead: lead, placeholder: placeholder, siteAlone: siteAlone)
            texts.privateCompactUnmarked = compact
            if lead == .notSecure {
                texts.privateHostOnly = Self.hostText(for: url, query: query, lead: nil, placeholder: placeholder, siteAlone: siteAlone)
            }
        }
        texts.compact = compact.map { isPrivateTint ? Self.privateMarked($0, onPage: true, style: hostStyle) : $0 }
        texts.mustFit = texts.compact ?? texts.resting
        return texts
    }

    /// "Reader — host", "Translated — host" or "Not Secure — host" for a pill too narrow for the
    /// words: the lead's symbol, then the host, so the mode stays said and the host whole (the
    /// head cut read "…ader — longwalk.example" beside the Messages glyph: store screenshots,
    /// 2026-12-07). The symbol is the lead's own (`Glyph.reader`, `.translate`, `.insecure`), as
    /// its menu item shows it. Nil without a lead word. `onCoal`: the symbol in the dark
    /// secondary colour, as `privateMarked` gives the text (an image keeps the colour it was
    /// drawn in, so the light one read dark on the private glass).
    static func compactLeadText(
        for url: URL?, lead: PillLead?, font: UIFont, onCoal: Bool = false, siteAlone: Bool = false
    ) -> NSAttributedString? {
        let glyph: Glyph
        switch lead {
        case .reader: glyph = .reader
        case .postView: glyph = .postView
        case .translated: glyph = .translate
        case .notSecure: glyph = .insecure
        case .private, nil: return nil
        }
        guard let host = url.flatMap(HostDisplay.host(of:)) else { return nil }
        let name = hostName(HostDisplay.parts(of: host), siteAlone: siteAlone)
        let symbol = UIImage(
            systemName: glyph.rawValue, withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small)
        )?.withTintColor(
            onCoal ? Palette.textSecondary.resolvedColor(with: PrivateLook.traits) : Palette.textSecondary,
            renderingMode: .alwaysOriginal
        )
        let text = NSMutableAttributedString()
        if let symbol {
            let attachment = sharedAttachment("\(glyph.rawValue) \(font.fontName) \(font.pointSize) \(onCoal)") { NSTextAttachment(image: symbol) }
            text.append(NSAttributedString(attachment: attachment))
        }
        text.append(NSAttributedString(string: " ", attributes: [.foregroundColor: Palette.textPrimary]))
        text.append(name)
        return text
    }

    /// The soft ground under the glass: off on the top band, whose glass already keeps the host
    /// legible (`ButtonBar.setScrimShown`).
    func setScrimShown(_ shown: Bool) {
        if scrim.isHidden == shown { scrim.isHidden = !shown }
    }

    /// Paper glass, or the private look while a private tab is on screen: Coal glass drawn
    /// dark (light text), the private mark before the host and in the field, and a dark keyboard
    /// that predicts and rewrites nothing (docs/decisions.md, "Private mode you can't miss").
    func setPrivate(_ isPrivate: Bool) {
        fieldCover?.removeFromSuperview()
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        effect.isInteractive = true
        glass.effect = effect
        Glass.setPrivateEdge(isPrivate, on: glass)
        scrim.isPrivate = isPrivate
        setPrivateLook(isPrivate)
        // On the effect view too: glass picks light or dark content from what is behind it, and
        // over a white page it drew dark text on Coal. Set there, it stays dark.
        glass.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        accessibilityLabel = isPrivate ? PillWords.privateAddress : PillWords.address
        resolveColors()
        if case .shown(let appearance) = darkPagesIndicator { applyPageAppearanceTint(appearance) }
        // The field says it too, for VoiceOver while editing (the pill is no element then).
        textField.accessibilityLabel = isPrivate ? String(localized: "Private, Search or enter address") : nil
        // Private, a long host loses its middle, never the mark at its start.
        hostLabel.lineBreakMode = isPrivate ? .byTruncatingMiddle : .byTruncatingHead
        display(url: url, notSecure: notSecure)
        // The field itself too: on the search sheet it sits over the paper card, so its own
        // controls (Dictate, Browse for Me) would take the card's light style on Coal.
        textField.overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        // The field's text too, fixed light on the always-dark private glass.
        textField.textColor = isPrivate ? .white : Palette.textPrimary
        textField.attributedPlaceholder = NSAttributedString(
            string: textField.placeholder ?? "",
            attributes: [.foregroundColor: Palette.placeholderInk]
        )
        // At once, with the glass, not at the button's next configuration update.
        if let reloadButton { applyReloadTint(reloadButton) }
        if let messagesButton { applyMessagesLook(messagesButton) }
        if let commentsButton { applyCommentsTint(commentsButton) }
        if let packageButton { applyPackageLook(packageButton) }
        if let listenButton { applyListenTint(listenButton) }
        if isPrivate, textField.leftView == nil { textField.leftView = makeFieldMark() }
        textField.leftViewMode = isPrivate ? .always : .never
        // iOS has no "don't learn" flag for the keyboard (docs/research/private-mode.md). The field
        // already corrects and spell-checks nothing; private, it also predicts, rewrites and
        // grammar-checks nothing, and the keyboard is dark like the bar.
        textField.keyboardAppearance = isPrivate ? .dark : .default
        applyPredictionTraits(lean: isPrivate || Self.leanFieldExperiment)
        if textField.isFirstResponder { textField.reloadInputViews() }
    }

    /// The field that opens with a change of mode has the new mode's color from its first frame: the
    /// glass eases to its new tint on the way up, and until it had, the light app's pale field stood on
    /// Coal, and the private one on paper. The color lies on the glass until the glass has it. Call after
    /// `setPrivate`.
    func coverWithMode() {
        fieldCover?.removeFromSuperview()
        let cover = UIView()
        cover.backgroundColor = isPrivateTint ? Palette.coalRaised : Palette.fieldOnSheet
        cover.cornerConfiguration = .capsule()
        cover.isUserInteractionEnabled = false
        fieldCover = cover
        UIView.performWithoutAnimation {
            glass.contentView.insertSubview(cover, at: 0)
            placeGlass()
        }
        UIView.animate(withDuration: Motion.stepFadeOut, delay: Motion.modeCoverHold, options: .allowUserInteraction) {
            cover.alpha = 0
        } completion: { _ in
            // cosmetic completion: it is clear by now.
            cover.removeFromSuperview()
        }
    }

    /// `-PlainPerfLeanField`, isolated test runs only: the field predicts, rewrites and
    /// grammar-checks nothing outside private tabs too, so a device run can measure what those
    /// traits cost the keyboard (`PerfTests.testMemoryWithTenTabsLeanField`). The simulators showed
    /// no time or memory for them once an outlier was repeated; a phone may load prediction models
    /// a simulator doesn't (docs/research/perf-pass-3.md). Only a real difference on the device
    /// would make giving them up the owner's call.
    static let leanFieldExperiment = TestIsolation.isActive
        && ProcessInfo.processInfo.arguments.contains("-PlainPerfLeanField")

    private func applyPredictionTraits(lean: Bool) {
        textField.inlinePredictionType = lean ? .no : .default
        textField.writingToolsBehavior = lean ? .none : .default
        textField.grammarCheckingType = lean ? .no : .default
        // The experiment also makes no smart quotes or dashes, as the measured side did.
        if Self.leanFieldExperiment {
            textField.smartQuotesType = .no
            textField.smartDashesType = .no
        }
    }

    /// The private mark at the field's leading edge while it edits in a private tab.
    private func makeFieldMark() -> UIView {
        // Its own colour, not a tint: UIKit's Increase Contrast copy of the tint can come out blue.
        let mark = UIImageView(image: UIImage(glyph: .privateMark)?.withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal))
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: hostStyle, scale: .small)
        mark.contentMode = .center
        mark.isAccessibilityElement = false
        // In a wrapper: the field sizes an image view to its image, which ran the mark into the
        // caret (design review). The wrapper keeps the gap.
        let size = mark.intrinsicContentSize
        let wrapper = UIView(frame: CGRect(x: 0, y: 0, width: size.width + Spacing.m, height: Metrics.tapTarget))
        mark.frame = CGRect(x: 0, y: ((Metrics.tapTarget - size.height) / 2).rounded(), width: size.width, height: size.height)
        wrapper.addSubview(mark)
        wrapper.isUserInteractionEnabled = false
        return wrapper
    }

    // MARK: Bar swipe

    /// How fast the hosts fade per unit of swipe: each is fully gone or in by 80% of the way, and
    /// both show at half opacity or more around the middle, so the pill never reads empty.
    private static let hostFadeRate: CGFloat = 1.25

    /// Starts a bar swipe toward the tab showing `url`: its host waits beside the current one,
    /// inside the glass, which itself never moves.
    func beginHostSlide(to url: URL?) {
        incomingHost?.removeFromSuperview()
        if !isSlidingHost {
            isSlidingHost = true
            updateLeadingGlyphs(animated: true)
        }
        let label = HostLabel()
        label.font = hostLabel.font
        label.adjustsFontForContentSizeCategory = true
        label.maximumContentSizeCategory = hostLabel.maximumContentSizeCategory
        label.textAlignment = .center
        // Its own page's cut, not the leaving one's: an empty tab's "New Tab" at its end, an
        // address at its head.
        label.lineBreakMode = url == nil ? .byTruncatingTail : .byTruncatingHead
        let query = url.flatMap(searchQuery).map(Self.oneLine)
        func text(siteAlone: Bool) -> NSAttributedString {
            Self.hostText(
                for: url, query: query, lead: nil, placeholder: PillWords.newTab, isPrivate: isPrivateTint, style: hostStyle, siteAlone: siteAlone
            )
        }
        label.attributedText = text(siteAlone: false)
        label.alpha = 0
        label.isAccessibilityElement = false
        let height = max(hostLabel.bounds.height, label.font.lineHeight)
        // The glyphs' end (Messages, Site Comments, Page Appearance) is the leading one: the right
        // in right-to-left, where Reload's room is the left. `restingHostSpan` takes left and right.
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let glyphsEdge = max(hostLeading.constant, hostClearsGlyphs.isActive ? hostClearsGlyphs.constant : 0)
        let parts = Self.hostParts(of: url, query: query, lead: nil)
        // Reload's room as the incoming page will rest: kept only where its name fits whole beside
        // it (`nameFitsBesideReload`), measured once per swipe, on the site alone where it has one.
        var trailingInset = hostTrailing.constant
        if reloadFace != .hidden, !isCompact {
            let name = parts.map { $0.subdomain.isEmpty ? label.attributedText : text(siteAlone: true) } ?? label.attributedText
            let fits = name.map { fitsBesideReload(Self.width(of: $0, font: label.font)) } ?? true
            trailingInset = fits ? -Self.reloadReserve : -(isSkinny ? CGFloat(FixedChoices.compactPillEndInset) : Spacing.l)
        }
        // The form the resting host will take there: the site alone where the whole host has no room.
        if let parts, !parts.subdomain.isEmpty,
           label.intrinsicContentSize.width > bounds.width - glyphsEdge + trailingInset {
            label.attributedText = text(siteAlone: true)
            label.hostLength = (parts.site as NSString).length
        } else if let parts {
            label.hostLength = (parts.whole as NSString).length
        }
        // Laid out as the resting host will be once the swipe lands (`display(url:)`), so it
        // arrives there with no sideways step: a long host beside Reload sits off center, cut
        // to the room between the ends.
        let x = Self.restingHostSpan(
            textWidth: label.intrinsicContentSize.width, width: bounds.width,
            leading: rtl ? -trailingInset : glyphsEdge,
            trailing: rtl ? glyphsEdge : -trailingInset, scale: traitCollection.displayScale
        )
        label.frame = CGRect(x: x.lowerBound, y: (hostLabel.center.y - height / 2).rounded(), width: x.upperBound - x.lowerBound, height: height)
        glass.contentView.addSubview(label)
        incomingHost = label
    }

    /// Where the resting host's label sits across a pill `width` wide, as its constraints place it:
    /// as wide as its text, but no wider than the room between `leading` and `trailing` (each end's
    /// inset); centered on the pill where it fits, else pushed in from the end it would cross.
    /// Rounded to the screen's pixels, as layout does.
    static func restingHostSpan(
        textWidth: CGFloat, width: CGFloat, leading: CGFloat, trailing: CGFloat, scale: CGFloat
    ) -> ClosedRange<CGFloat> {
        let pixel = max(scale, 1)
        func round(_ value: CGFloat) -> CGFloat { (value * pixel).rounded() / pixel }
        let room = max(0, width - leading - trailing)
        let labelWidth = min(ceil(textWidth * pixel) / pixel, room)
        var x = (width - labelWidth) / 2
        x = min(max(x, leading), width - trailing - labelWidth)
        return round(x)...round(x + labelWidth)
    }

    /// Moves the hosts with the page: `progress` is the page's offset over its width (negative
    /// toward the next tab). The current host slides and fades out, the neighbour's in.
    func slideHost(progress: CGFloat) {
        let travel = bounds.width * 0.5
        let p = min(max(progress, -1), 1)
        hostLabel.transform = CGAffineTransform(translationX: p * travel, y: 0)
        // A crossfade that overlaps, so some host always reads mid-swipe.
        hostLabel.alpha = max(0, 1 - abs(p) * Self.hostFadeRate)
        guard let incoming = incomingHost else { return }
        let side: CGFloat = p < 0 ? 1 : -1
        incoming.transform = CGAffineTransform(translationX: (p + side) * travel, y: 0)
        incoming.alpha = min(1, abs(p) * Self.hostFadeRate)
    }

    /// Ends a bar swipe: the current host comes back (the new tab's host arrives through
    /// `display(url:)` when it switched).
    func endHostSlide() {
        incomingHost?.removeFromSuperview()
        incomingHost = nil
        hostLabel.transform = .identity
        hostLabel.alpha = isEditing ? 0 : 1
        if isSlidingHost {
            isSlidingHost = false
            updateLeadingGlyphs(animated: true)
        }
    }

    /// The field is about to open: before the bar's rules for it hide Reload and the glyphs, the
    /// name's room and place, and Reload beside it, are kept for the way out (`setFocusProgress`).
    func willOpen() {
        guard !isEditing, leavingHostRoom == nil, yieldWidth > 0 else { return }
        leavingHostRoom = hostRoom
        reloadLeaves = (reloadButton?.alpha ?? 0) > 0
    }

    /// Switches between the resting pill and the search field. Animatable: call it inside an
    /// animation block to cross over with the move.
    func setEditing(_ editing: Bool) {
        if editing { willOpen() }
        leavingReload = 0
        isEditing = editing
        if editing {
            // Opened without a finger (a key, a new tab): from the middle.
            rim.origin = touched ?? 0.5
            touched = nil
        }
        // At once here; as the search sheet opens, `setFocusProgress` has them take turns.
        UIView.performWithoutAnimation {
            hostLabel.alpha = editing ? 0 : 1
            textField.alpha = editing ? 1 : 0
        }
        textField.isUserInteractionEnabled = editing
        progressBar.isHidden = editing
        if !editing, leavingHostRoom != nil {
            leavingHostRoom = nil
            reloadLeaves = false
            applyReloadRoom()
        }
        applyReloadShown()
        applyGlyphFades()
        // At once, with the host: the field takes the pill's whole width.
        updateLeadingGlyphs(animated: false)
    }

    // MARK: Compact (the skinny bar)

    /// The glass's and the rim's top and bottom: inset from the pill's frame while compact.
    private var drawnInset: CGFloat = 0
    /// The skinny bar's pill (Tab Layout Left or Right; owner, 2026-12-01: "the address bar and
    /// text field become more compact"): drawn `FixedChoices.compactPillHeight` tall inside the
    /// row's 44 pt frame, which still takes the touches, with the subheadline style for the host
    /// and the field (Dynamic Type still scales it), tighter ends and a smaller Reload.
    private(set) var isSkinny = false

    func setCompact(_ compact: Bool) {
        guard compact != isSkinny else { return }
        isSkinny = compact
        let inset = compact ? max(0, (CGFloat(FixedChoices.topBarHeight) - CGFloat(FixedChoices.compactPillHeight)) / 2) : 0
        drawnInset = inset
        setNeedsLayout()
        hostLabel.font = .preferredFont(forTextStyle: hostStyle)
        textField.font = .preferredFont(forTextStyle: hostStyle, compatibleWith: textField.traitCollection)
        let end = compact ? CGFloat(FixedChoices.compactPillEndInset) : Spacing.l
        if hostLeading.constant != end { hostLeading.constant = end }
        applyReloadRoom()
        if let reloadButton {
            reloadButton.configuration?.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: compact)
        }
        messagesButton?.configuration?.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: compact)
        commentsButton?.configuration?.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: compact)
        packageButton?.configuration?.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: compact)
        listenButton?.configuration?.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: compact)
        privateFit = nil
        // The texts were drawn at the other size: the private mark and word, the warning's symbol.
        display(url: url, notSecure: notSecure)
        if textField.leftView != nil { textField.leftView = makeFieldMark() }
        setNeedsLayout()
    }

    /// The host's and the field's text style: the compact pill's subheadline, else the body.
    private var hostStyle: UIFont.TextStyle { isSkinny ? .subheadline : .body }

    /// The size the glass is drawn at: the frame, less the skinny bar's insets.
    var drawnSize: CGSize { glass.bounds.size == .zero ? bounds.size : glass.bounds.size }

    /// Reload keeps its 44 pt target on the skinny bar, where the glass it sits in is 36 pt tall:
    /// a touch in the frame's margin above or below it still reaches it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // The sheet under it takes the touch (`SearchSheet.isStillToCome`).
        if isStillToOpen() { return nil }
        if isSkinny, let reloadButton, reloadButton.isUserInteractionEnabled, reloadButton.alpha > 0.01,
           reloadButton.bounds.contains(reloadButton.convert(point, from: self)),
           !glass.frame.contains(point) {
            return reloadButton
        }
        for glyph in [messagesButton, listenButton, commentsButton, packageButton] {
            if isSkinny, let glyph, glyph.isUserInteractionEnabled, glyph.alpha > 0.01,
               glyph.bounds.contains(glyph.convert(point, from: self)), !glass.frame.contains(point) {
                return glyph
            }
        }
        return super.hitTest(point, with: event)
    }

    private static func reloadSymbol(compact: Bool) -> UIImage.SymbolConfiguration {
        UIImage.SymbolConfiguration(textStyle: compact ? .subheadline : .body, scale: compact ? .small : .medium)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
    }

    // MARK: Reload

    /// The glyph shows: a page (`reloadFace`), room for it (`reloadYields`), the pill resting
    /// and not collapsing.
    private var reloadShown: Bool { reloadFace != .hidden && !reloadYields && !isEditing && reloadFade == 1 }

    /// The site's name would not fit whole beside Reload: Reload and Stop give their room to it
    /// ("stackoverflow.com" on the SE's and the 402 pt phones' pill), and come back when it fits;
    /// "x.com" keeps Reload on every phone's pill. The page sheet keeps Reload and Stop, and pull to refresh
    /// still reloads. Measured, never by device; kept while the bar collapses and while the field
    /// is open, whose texts are not the resting pill's (docs/decisions.md, "Reload yields when the
    /// name does not fit").
    private(set) var reloadYields = false

    /// Whether the shortest whole form of the name (`shortestWhole`) fits between the leading
    /// glyphs the page wants and Reload's slot, at the resting width (`yieldWidth`). The glyphs
    /// count whether or not they have yielded, and Reload and Stop share one slot, so the answer
    /// depends only on the name, the font, the width and which glyphs the page has: nothing it
    /// changes feeds back into it, and it cannot flip back and forth (no width margin needed).
    /// One width per text and font (`wholeMeasured`), one subtraction per layout pass.
    private var nameFitsBesideReload: Bool {
        guard let text = shortestWhole else { return true }
        let width: CGFloat
        if let last = wholeMeasured, last.text === text, last.font == hostLabel.font {
            width = last.width
        } else {
            width = Self.width(of: text, font: hostLabel.font)
            wholeMeasured = (text, hostLabel.font, width)
        }
        return fitsBesideReload(width)
    }

    /// A name `width` wide fits between the leading glyphs the page wants and Reload's slot.
    private func fitsBesideReload(_ width: CGFloat) -> Bool {
        let glyphs = (messagesFace != .hidden ? 1 : 0) + (commentsWanted ? 1 : 0) + (darkPagesIndicator != .hidden ? 1 : 0)
            + (listenFace != .off ? 1 : 0) + (packageFace != .hidden ? 1 : 0)
        let leading = glyphs > 0 ? Spacing.xxs + CGFloat(glyphs) * Metrics.tapTarget : hostLeading.constant
        return width <= yieldWidth - leading - Self.reloadReserve
    }
    private var wholeMeasured: (text: NSAttributedString, font: UIFont?, width: CGFloat)?

    /// A new name, width or set of glyphs may change the answer: Reload fades out or in and the
    /// host takes or gives back its room. In a layout pass (`animated` false) the change rides the
    /// width's own animation (a rotation's, a resize's); otherwise Reload fades on `Motion.quick`
    /// (Reduce Motion: the same fade, alpha only). Only a change touches the views. True when
    /// the host's room changed.
    @discardableResult
    private func updateReloadYield(animated: Bool = false) -> Bool {
        guard !isCompact, !isEditing, yieldWidth > 0 else { return false }
        let yields = !nameFitsBesideReload
        guard yields != reloadYields else { return false }
        reloadYields = yields
        let moved = applyReloadRoom()
        if animated, reloadFace != .hidden, window != nil, UIView.areAnimationsEnabled, UIView.inheritedAnimationDuration == 0 {
            // Touches follow the answer at once; the fade follows.
            if yields { reloadButton?.isUserInteractionEnabled = false }
            UIView.animate(Motion.quick, changes: { self.applyReloadShown() })
        } else {
            applyReloadShown()
        }
        updateAccessibilityElements()
        return moved
    }

    /// The host's trailing room: Reload's slot while it shows there, else the pill's end. True
    /// when it changed.
    @discardableResult
    private func applyReloadRoom() -> Bool {
        // The name on its way out stays where it stood (`willOpen`).
        guard leavingHostRoom == nil else { return false }
        let end = isSkinny ? CGFloat(FixedChoices.compactPillEndInset) : Spacing.l
        let constant = reloadFace == .hidden || reloadYields ? -end : -Self.reloadReserve
        guard hostTrailing.constant != constant else { return false }
        hostTrailing.constant = constant
        return true
    }

    /// Reload, Stop or nothing at the trailing end, from `ControlRules.pillReload`. Called with
    /// each chrome update; only a change touches the views.
    func setReload(_ face: PillReloadFace) {
        guard face != reloadFace else { return }
        let wasHidden = reloadFace == .hidden
        reloadFace = face
        let isNew = reloadButton == nil
        if face != .hidden {
            let button = reloadButton ?? makeReloadButton()
            let reload = face == .reload
            button.configuration?.image = UIImage(systemName: reload ? "arrow.clockwise" : "xmark")
            button.accessibilityLabel = reload ? String(localized: "Reload") : String(localized: "Stop")
            LargeContent.set(button, title: button.accessibilityLabel, image: button.configuration?.image)
            button.accessibilityIdentifier = reload ? "pill.reload" : "pill.stop"
            // Reload Without Cache: the long press's menu, and VoiceOver's action.
            button.menu = reload ? reloadMenu : nil
            button.accessibilityCustomActions = reload ? [UIAccessibilityCustomAction(
                name: String(localized: "Reload Without Cache")
            ) { [weak self] _ in
                self?.reloadFromOriginChosen()
                return true
            }] : nil
        }
        // The host's room changes only between a page and none; Reload and Stop share the slot.
        if wasHidden != (face == .hidden), applyReloadRoom() { fitHostText() }
        reloadWaits = face != .hidden && (reloadWaits || (wasHidden && (morphRestWidth != nil || (isNew && isEditing))))
        if wasHidden, face != .hidden, !reloadWaits { fadeReloadIn() } else { applyReloadShown() }
        updateAccessibilityElements()
    }

    /// The address as the resting label draws it: the top band draws the same, so the two never
    /// say or fit it differently (`TopBand.show`).
    struct HostDrawing: Equatable {
        let text: NSAttributedString
        let hostLength: Int?
        let font: UIFont?
        let color: UIColor?
        let lineBreakMode: NSLineBreakMode
        let size: CGSize
    }
    /// Nil without a page: the placeholder is no address.
    var hostDrawing: HostDrawing? {
        guard url != nil, let text = hostLabel.attributedText else { return nil }
        return HostDrawing(
            text: text, hostLength: hostLabel.hostLength, font: hostLabel.font, color: hostLabel.textColor,
            lineBreakMode: hostLabel.lineBreakMode, size: hostLabel.bounds.size
        )
    }
    /// The resting label laid out or moved: its place, its text, its host or its room may be new (`hostDrawing`). Never
    /// called by the collapse's own frames, which move the pill by transform.
    var onHostLayout: () -> Void = {}

    /// The host text's center from the pill's center, untransformed (it shifts off center when
    /// Page Appearance or Reload takes room): the top band's host starts from it (`TopBand.apply`).
    var hostTextOffset: CGPoint {
        // In the pill's own coordinates: the glass is inset from it on the skinny bar.
        let center = hostLabel.superview.map { convert(hostLabel.center, from: $0) } ?? hostLabel.center
        return CGPoint(x: center.x - bounds.midX, y: center.y - bounds.midY)
    }

    /// The bar's collapse (0 at rest, 1 the compact pill): the glyph fades out over the first
    /// third, so the compact pill is the host alone (it takes a tap that brings the bar back,
    /// nothing else), and touches go to the pill once it starts to go. Alpha only.
    func setCollapse(_ progress: CGFloat) {
        let fade = max(0, 1 - min(max(progress, 0), 1) * 3)
        guard fade != reloadFade else { return }
        let wasShown = reloadShown
        let glyphsWereShown = (messagesShown, listenShown, commentsShown, packageShown, darkPagesShown)
        reloadFade = fade
        applyReloadShown()
        applyGlyphFades()
        if wasShown != reloadShown || glyphsWereShown != (messagesShown, listenShown, commentsShown, packageShown, darkPagesShown) {
            updateAccessibilityElements()
        }
    }

    /// The host's room as the field opened (`willOpen`), kept while it is open: Reload and the glyphs leave at
    /// once, and the name fading out reworded itself into their room ("⚠ host" became "Not Secure
    /// — host" on the phone's bar).
    private var leavingHostRoom: CGFloat?

    /// The width the host may take: the capsule less its ends (the leading glyphs' room at the
    /// leading one, Reload's at the trailing one).
    private var hostRoom: CGFloat {
        if let leavingHostRoom { return leavingHostRoom }
        let glyphs = (showsDarkPages ? Metrics.tapTarget : 0) + leadingReserve
        let leading = glyphs > 0 ? Spacing.xxs + glyphs : hostLeading.constant
        return yieldWidth - leading + hostTrailing.constant
    }

    /// Ink, or `Palette.privateGlyph` on the always-dark private glass, as the bar's glyphs (the
    /// glass picks its content's style from the page behind it, which drew the glyph dark on the
    /// violet).
    private var reloadTint: UIColor { isPrivateTint ? Palette.privateGlyph : Palette.textPrimary }

    /// The room the host keeps at the trailing end while the glyph shows: its 44 pt target, 2 pt
    /// in from the capsule's end, and a 4 pt gap.
    private static let reloadReserve: CGFloat = Metrics.tapTarget + Spacing.xxs + Spacing.xs

    /// Where it stands, whatever is animating around it: it never travels over the name.
    private func fadeReloadIn() {
        guard window != nil, UIView.areAnimationsEnabled else { return applyReloadShown() }
        UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.allowUserInteraction, .curveLinear]) {
            self.applyReloadShown()
        }
    }

    /// How much of Reload still shows as the field opens (`setFocusProgress`).
    private var leavingReload: CGFloat = 0
    /// Reload stood beside the name as the field opened, whatever the rules say of it since.
    private var reloadLeaves = false

    private func applyReloadShown() {
        guard let reloadButton else { return }
        let alpha = isEditing
            ? (reloadLeaves ? reloadFade * leavingReload : 0)
            : reloadFace == .hidden || reloadYields || reloadWaits ? 0 : reloadFade
        if reloadButton.alpha != alpha { reloadButton.alpha = alpha }
        // Only at rest: a tap on a collapsing pill brings the bar back, never reloads.
        let interactive = alpha == 1 && !isEditing
        if reloadButton.isUserInteractionEnabled != interactive { reloadButton.isUserInteractionEnabled = interactive }
    }

    /// `reloadTint` as the glyph's colour; on Coal, fixed in every state (`makeReloadButton`).
    private func applyReloadTint(_ button: UIButton) {
        let color = reloadTint
        button.configuration?.baseForegroundColor = color
        button.configuration?.imageColorTransformer = isPrivateTint ? UIConfigurationColorTransformer { _ in color } : nil
    }

    private func makeReloadButton() -> UIButton {
        var configuration = UIButton.Configuration.plain()
        // Semibold at the text size: the bar's glyphs are medium at 19 pt, and a medium stroke at
        // the body size read thinner, so dimmer, than theirs beside it, most on Coal (design
        // review 2026-12-01). One stroke weight across the row.
        configuration.preferredSymbolConfigurationForImage = Self.reloadSymbol(compact: isSkinny)
        configuration.baseForegroundColor = reloadTint
        configuration.contentInsets = .zero
        let button = ReloadButton(configuration: configuration)
        // The tint has the last word in every state, as the bar's private glyphs: nothing the
        // glass or the button would dim it to (the bar's `configurationUpdateHandler`).
        button.configurationUpdateHandler = { [weak self] button in self?.applyReloadTint(button) }
        // Inside its 44 pt target at the accessibility sizes too, as the field's options.
        button.maximumContentSizeCategory = .extraExtraExtraLarge
        // Large on a long press at those sizes; the name and glyph follow the face (`setReload`).
        LargeContent.show(button, title: nil, image: nil)
        button.showsMenuAsPrimaryAction = false
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addAction(UIAction { [weak self] _ in self?.reloadTapped() }, for: .primaryActionTriggered)
        glass.contentView.addSubview(button)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            button.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -Spacing.xxs),
        ])
        // Its place now, not in the next layout: an animated one brought it in from the corner.
        button.alpha = 0
        // Nothing moves before the pill is in a window, and at launch it would lay the whole bar out twice.
        if window != nil { UIView.performWithoutAnimation { glass.contentView.layoutIfNeeded() } }
        reloadButton = button
        return button
    }

    /// The long press's one choice, named for what it does (Safari calls it "Reload Page From
    /// Origin", Chrome "Hard Reload"). The system's menu plays its own haptic as it opens.
    private lazy var reloadMenu: UIMenu = {
        let action = UIAction(
            title: String(localized: "Reload Without Cache"), subtitle: String(localized: "Fresh from the site"),
            image: UIImage(systemName: "arrow.clockwise")
        ) { [weak self] _ in self?.reloadFromOriginChosen() }
        action.accessibilityIdentifier = "pill.reloadFromOrigin"
        return UIMenu(children: [action])
    }()

    /// No haptic: the progress bar answers at once (haptics rule 1, as the page sheet's Reload).
    private func reloadTapped() {
        switch reloadFace {
        case .reload: onReload()
        case .stop: onStop()
        case .hidden: break
        }
    }

    /// The shell plays its haptic (`reloadPageFromOrigin`).
    private func reloadFromOriginChosen() {
        onReloadFromOrigin()
    }

    /// The search sheet starts to open, or to close from `progress`: the border's part (`FocusRim`).
    func borderComes() { rim.comes() }
    /// `held`: a finger has it, and may take it to either end and back.
    func borderLeaves(from progress: CGFloat, held: Bool = false) { rim.leaves(from: progress, held: held) }
    /// The opening is on its way from `start`, in media time.
    /// Its glass has not begun yet: then it begins with the glass. `withGlass` false: the glass's
    /// start is not known before the coming commit; asked again after it, the border takes it.
    func growBorder(at start: CFTimeInterval, withGlass: Bool = true) {
        let drawn = withGlass ? glassStart : nil
        rim.grow(at: drawn.flatMap { $0 == 0 ? nil : $0 } ?? start, atCommit: drawn == 0)
    }

    /// What the search sheet's progress moves and fades of the pill, for the render server
    /// (`RenderedMotion`).
    /// The glass's size is not among them (`playMorph`).
    /// Nor is the color over it, which has the glass's (`coverWithMode`).
    var movingLayers: [CALayer] {
        [layer, scrim.layer] + borderLayers + glass.contentView.subviews.filter { $0 !== fieldCover }.map(\.layer)
    }
    /// Those whose place and size follow the glass's (`RenderedMotion.play`).
    var borderLayers: [CALayer] { rim.movingLayers }

    /// The focus rim and the words follow the sheet's progress (0 resting, 1 open).
    /// Opening, the site's name goes, then the address comes, never both: over each other they read
    /// as doubled text. Closing, the name is back at once with the page's glyphs (`setEditing`): the
    /// address would run under them.
    func setFocusProgress(_ progress: CGFloat, moving: Bool = false) {
        rim.openWidth = bounds.width
        rim.setProgress(progress, moving: moving)
        guard isEditing else { return }
        let words = SearchSheetGeometry.words(progress: progress)
        if hostLabel.alpha != words.host { hostLabel.alpha = words.host }
        if textField.alpha != words.field { textField.alpha = words.field }
        // Reload leaves with the name, in its place beside it.
        if leavingReload != words.host {
            leavingReload = words.host
            applyReloadShown()
        }
    }

    // MARK: The search sheet's morph

    /// The resting pill's width while the search sheet's morph scales the pill to it: the glyphs
    /// that yield to the host decide by it, so they are already as they will rest (Messages had
    /// shown through the morph and gone as it landed, the host jumping into its room).
    private var morphRestWidth: CGFloat?
    /// The width the glyphs measure their room against: the resting width during the morph.
    private var yieldWidth: CGFloat { morphRestWidth ?? bounds.width }

    /// The host's width while the pill morphs to a narrower rest: the rest's own room, so the
    /// host is cut as it will rest from the morph's first frame instead of changing at its end.
    /// The search sheet's morph scales the pill now (`setMorphScale`): the chrome probe notes it,
    /// so a frame of the morph is never read as the bar at rest. Debug builds only (the probe's).
    #if DEBUG
    private(set) var isSheetMorphing = false
    #endif

    /// The glass's size as a share of the pill's while the search sheet's morph draws it between the
    /// open field and the resting pill (`setMorphScale`).
    private var morphShare: CGSize?
    private var morphAnimator: UIViewPropertyAnimator?
    /// The name UIKit gave that animation of the glass's size: "bounds.size", or a numbered one while
    /// the glass still moves for something else (the bar's new shape).
    private var morphKey: String?
    private var glassStandsAway = false
    /// The glass is on its way (`playMorph`).
    var playsMorph: Bool { morphAnimator?.state == .active }
    /// A step of the morph is being placed: a layout pass has nothing of the content to fit again.
    private var isPlacingMorph = false

    private lazy var hostMorphRoom: NSLayoutConstraint = hostLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 0)

    /// The search sheet's morph takes the pill between the open field and the resting pill. The pill
    /// is laid out open and only moves (`SearchSheetGeometry.transform`); its glass, border and ground
    /// are drawn at their real size for each step, `sx` and `sy` of the open one from its corner.
    /// Scaled instead, the round ends were squeezed into ovals and jumped round as the pill landed
    /// (owner, 2026-12-23: "then it settles and boom it gets rounded"). The render server
    /// draws them all (`playMorph`, `RenderedMotion`).
    ///
    /// The field keeps its open size; the glyphs follow the ends they are pinned to; the host stands
    /// where it will rest. While the pill is between the two the content is clipped to the glass, so
    /// a long address never draws outside it. `restWidth`: the resting pill's width, for the host's
    /// room. `landing`: the pill is on its way to rest (the field closed), from its first frame, when
    /// the size is still the open one: the host is laid out as it will rest from then on.
    /// `animated`: inside the animation that plays it (`playMorph`).
    func setMorphScale(x sx: CGFloat, y sy: CGFloat, restWidth: CGFloat?, landing: Bool = false, animated: Bool = false) {
        let morphing = abs(sx - 1) > 0.001 || abs(sy - 1) > 0.001 || (landing && restWidth != nil)
        #if DEBUG
        isSheetMorphing = morphing
        #endif
        let content = glass.contentView
        if content.clipsToBounds != morphing { content.clipsToBounds = morphing }
        // The clip has the glass's round ends: what leaves at an end never shows past them.
        let radius = morphing ? sy * (bounds.height - 2 * drawnInset) / 2 : 0
        if content.layer.cornerRadius != radius { content.layer.cornerRadius = radius }
        // The completion sits over the glass, outside the content's clip: it
        // steps out while the sheet morphs the pill and is back at rest (the field keeps it).
        if addressField.completionPaused != morphing { addressField.completionPaused = morphing }
        // The glyphs yield as they will at rest, from the morph's first frame (a quick fade).
        let restAt = morphing ? restWidth : nil
        if restAt != morphRestWidth {
            morphRestWidth = restAt
            // Reload too takes its resting state from the morph's first frame.
            updateReloadYield()
            // Messages and Site Comments (and Page Appearance) take their resting places as the
            // close starts, in their own fade and slide.
            let yields = leadingYields
            if yields.messages != messagesYields || yields.comments != commentsYields || yields.package != packageYields
                || appearanceShouldYield != appearanceYields {
                updateLeadingGlyphs(animated: true)
            }
            // The host's text as it will rest: the warning in words or as its symbol, by the
            // resting room (`hostRoom` reads the resting width while it is set).
            fitHostText()
        }
        // The host's room at rest, set once per morph (a layout of the pill only then).
        let room = restWidth.map { _ in max(0, hostRoom) }
        if morphing, let room, room < hostLabel.bounds.width - 0.5 || hostMorphRoom.isActive {
            if hostMorphRoom.constant != room || !hostMorphRoom.isActive {
                hostMorphRoom.constant = room
                hostMorphRoom.isActive = true
                UIView.performWithoutAnimation { layoutIfNeeded() }
            }
        } else if !morphing, hostMorphRoom.isActive {
            hostMorphRoom.isActive = false
            setNeedsLayout()
        }
        let share = morphing && sx > 0 && sy > 0 ? CGSize(width: sx, height: sy) : nil
        if share != morphShare || glassStandsAway {
            morphShare = share
            glassStandsAway = false
            isPlacingMorph = true
            let place = {
                self.placeGlass()
                self.placeGrabber()
                self.glass.layoutIfNeeded()
            }
            if animated { place() } else { UIView.performWithoutAnimation(place) }
            isPlacingMorph = false
        }
        let label = hostLabel
        guard morphing, let restWidth else {
            if label.transform != .identity { label.transform = .identity }
            if !morphing, reloadWaits {
                reloadWaits = false
                fadeReloadIn()
            }
            return
        }
        // Where the host will rest from the pill's middle: centered, unless the glyphs or Reload push
        // it (`hostLeading`, `hostTrailing`), so it lands without a shift.
        let w = label.bounds.width
        let glyphs = (showsDarkPages ? Metrics.tapTarget : 0) + leadingReserve
        let lead = leavingHostRoom != nil && hostClearsGlyphs.isActive ? hostClearsGlyphs.constant
            : glyphs > 0 ? Spacing.xxs + glyphs : hostLeading.constant
        let rest = min(max(restWidth / 2, lead + w / 2), restWidth + hostTrailing.constant - w / 2)
        let offset = (rest - restWidth / 2) * (effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1)
        label.transform = CGAffineTransform(translationX: content.bounds.midX + offset - label.center.x, y: 0)
    }

    /// Plays the glass from `from` to `to` (`setMorphScale`'s sizes) on `spring`, `delay` from now.
    /// UIKit's own animation: the glass is private layers that match one another's size, and one of
    /// them takes no keyframes. The render server draws it, from one layout.
    func playMorph(from: CGSize, to: CGSize, restWidth: CGFloat, spring: UISpringTimingParameters, after delay: TimeInterval) {
        endMorph()
        UIView.performWithoutAnimation { setMorphScale(x: from.width, y: from.height, restWidth: restWidth, landing: true) }
        let animator = UIViewPropertyAnimator(duration: 0, timingParameters: spring)
        animator.addAnimations { self.setMorphScale(x: to.width, y: to.height, restWidth: restWidth, landing: true, animated: true) }
        let others = Set(glass.layer.animationKeys() ?? [])
        animator.startAnimation(afterDelay: delay)
        morphAnimator = animator
        morphKey = glass.layer.animationKeys()?.first { $0.hasPrefix("bounds.size") && !others.contains($0) }
    }

    /// The glass's animation as UIKit made it (`playMorph`), and its layer: when it starts.
    var glassMotion: (CAAnimation, CALayer)? {
        guard playsMorph, let morphKey, let motion = glass.layer.animation(forKey: morphKey) else { return nil }
        return (motion, glass.layer)
    }
    /// When that animation began, in media time: 0 until it is committed, nil without one.
    var glassStart: CFTimeInterval? {
        glassMotion.map { motion, layer in motion.beginTime == 0 ? 0 : layer.convertTime(motion.beginTime, to: nil) }
    }

    /// Takes the glass's animation off, wherever it is; the next `setMorphScale` places it.
    func endMorph() {
        guard let animator = morphAnimator else { return }
        morphAnimator = nil
        morphKey = nil
        guard animator.state == .active else { return }
        animator.stopAnimation(true)
        // It stands where it was seen: the next size is set even where it is the one asked for last.
        glassStandsAway = true
    }

    /// The soft ground under the glass alone, for a step of the morph: its shape is a path, which has
    /// no size to draw between.
    func setMorphGround(_ share: CGSize) {
        scrim.shapes = [drawnBounds(share)]
    }

    /// Shows `accessory` at the field's trailing end. No layout outside the field: its text area
    /// is the field's own business within the pill. While the field is in use the change moves
    /// (`FieldOptions.show`); before it opens and as it closes it is simply so.
    func setAccessory(_ next: Accessory) {
        // Typing goes on: room held back from a long text is given with the edit.
        addressField.takeHeldRoomAfterEdit()
        guard next != accessory else { return }
        accessory = next
        // Seen, and not only in use: as the field closes they change on the way out too.
        let animated = textField.alpha > 0 && window != nil
        let options = fieldOptions
        let leaves = options.shown
        var shown: [FieldOptions.Option] = []
        switch next {
        case .none: break
        case .clear: shown = [.clear]
        case .copy:
            copyToken += 1
            setCopyGlyph(copied: false, animated: false)
            shown = [.copy]
        case .options(let mic, let browse, let armed):
            if browse { shown.append(.browse) }
            if let mic {
                shown.append(.mic)
                let listens = mic == .listening
                options.mic.setFace(.init(symbol: "mic", isOn: listens), animated: animated)
                relabel(options.mic, listens ? String(localized: "Stop Dictation") : String(localized: "Dictate"))
            }
            if browse {
                options.browse.setFace(.init(symbol: "binoculars", isOn: armed), animated: animated)
                options.browse.accessibilityValue = armed ? String(localized: "On") : nil
            }
        }
        // An option that is on is seen to turn off before Clear takes its place; its own fade out
        // ends with the circle.
        var stops: TimeInterval = 0
        for option in [FieldOptions.Option.mic, .browse] {
            guard !shown.contains(option), let button = options.madeButton(option), button.face.isOn else { continue }
            button.setFace(.init(symbol: button.face.symbol), animated: animated)
            if animated { stops = Motion.prefersCrossfade ? Motion.crossfadeDuration : Motion.optionTurn.duration - Motion.stepFadeOut }
        }
        if !shown.contains(.mic), let mic = options.madeButton(.mic) { relabel(mic, String(localized: "Dictate")) }
        if !shown.contains(.browse) { options.madeButton(.browse)?.accessibilityValue = nil }
        options.show(shown, animated: animated, after: stops)
        addressField.setTrailingRoom(
            options.room, after: animated && leaves.contains { !shown.contains($0) } ? stops + Motion.stepFadeOut : 0
        )
        // The placeholder says what Return will do.
        let armed = if case .options(_, _, true) = next { true } else { false }
        let placeholder = armed ? PillWords.askBrowseForMe : PillWords.placeholder
        if textField.placeholder != placeholder {
            if animated, (textField.text ?? "").isEmpty { turnPlaceholder(textField.placeholder) }
            textField.attributedPlaceholder = NSAttributedString(
                string: placeholder, attributes: [.foregroundColor: Palette.placeholderInk]
            )
        }
    }

    /// The placeholder's words change while the circle grows: the old ones fade out, then the new
    /// ones in, never over each other. The words' own label, not the field: a fade of the field
    /// would show the options twice.
    private func turnPlaceholder(_ old: String?) {
        guard let words = textField.subviews.lazy.compactMap({ $0 as? UILabel }).first(where: { $0.text == old }) else { return }
        if let leaving = words.snapshotView(afterScreenUpdates: false) {
            leaving.frame = words.frame
            leaving.alpha = CGFloat(words.layer.presentation()?.opacity ?? 1)
            leaving.isUserInteractionEnabled = false
            textField.insertSubview(leaving, belowSubview: words)
            UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: .curveLinear) {
                leaving.alpha = 0
            } completion: { _ in leaving.removeFromSuperview() }
        }
        let arrive = CABasicAnimation(keyPath: "opacity")
        arrive.fromValue = 0
        arrive.toValue = 1
        arrive.duration = Motion.suggestionFade
        arrive.beginTime = words.layer.convertTime(CACurrentMediaTime(), from: nil) + Motion.stepFadeOut
        arrive.fillMode = .backwards
        words.layer.add(arrive, forKey: "placeholder")
    }

    /// The listening microphone swells once: it still listens.
    func nudgeMicrophone() {
        guard case .options(.listening?, _, _) = accessory else { return }
        fieldOptions.mic.nudge()
    }

    /// Clear, as the system's own clear button: the delegate is asked, and the field says it changed.
    private func clearTapped() {
        guard textField.delegate?.textFieldShouldClear?(textField) ?? true else { return }
        textField.unmarkText()
        guard let all = textField.textRange(from: textField.beginningOfDocument, to: textField.endOfDocument) else { return }
        // As an edit, so undo brings the text back; the field may or may not tell of it itself.
        var told = false
        let listener = UIAction { _ in told = true }
        textField.addAction(listener, for: .editingChanged)
        textField.replace(all, withText: "")
        textField.removeAction(listener, for: .editingChanged)
        if !told { textField.sendActions(for: .editingChanged) }
    }

    private func copyTapped() {
        onCopy()
        copyToken += 1
        let token = copyToken
        setCopyGlyph(copied: true, animated: true)
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.copiedConfirmation) { [weak self] in
            guard let self, self.copyToken == token else { return }
            self.setCopyGlyph(copied: false, animated: true)
        }
    }

    /// The copy glyph, or a check mark for a moment after a copy: same size, so nothing moves.
    private func setCopyGlyph(copied: Bool, animated: Bool) {
        fieldOptions.copyLink.setFace(.init(symbol: copied ? "checkmark" : "link", isAccent: true), animated: animated)
        relabel(fieldOptions.copyLink, copied ? String(localized: "Copied") : String(localized: "Copy Link"))
    }

    /// Hides the field's caret while the sheet grows (`true`), and shows it once it is at rest
    /// (`false`), so nothing but the text rides with the field.
    func holdSelectionHighlight(_ hold: Bool) {
        addressField.holdsCaret = hold
    }

    /// The field as an inline completion sees it (`InlineCompletionController`).
    var completionField: InlineCompletionField { addressField }

    /// Backspace in the field: true when it was used (it took a completion away).
    var onDeleteBackward: () -> Bool {
        get { addressField.onDeleteBackward }
        set { addressField.onDeleteBackward = newValue }
    }

    /// A key the completion answers (Right Arrow, End, Tab, Escape, Forward Delete): true when used.
    var onCompletionKey: (InlineCompletionKey) -> Bool {
        get { addressField.onCompletionKey }
        set { addressField.onCompletionKey = newValue }
    }

    /// The change the field is making may be a key's: not Paste (the edit menu, the shortcuts
    /// bar, ⌘V) and not dictation. UIKit says no more about where a change comes from: the
    /// keyboard's insertion reaches the delegate through the field editor, never through the
    /// field's own `insertText` (measured). A paste or drop of more than one character never
    /// completes anyway (`InlineCompletionController` completes only one typed character).
    var isKeystroke: Bool {
        !addressField.isPasting && textField.textInputMode?.primaryLanguage != "dictation"
    }

    /// The drawn completion no longer fits where it belongs (the field narrowed, the text scrolled):
    /// it must go, so Return and Backspace never act on what can't be seen.
    var onCompletionUndrawable: () -> Void {
        get { addressField.onCompletionUndrawable }
        set { addressField.onCompletionUndrawable = newValue }
    }

    private var addressField: AddressField {
        // swiftlint:disable:next force_cast
        textField as! AddressField
    }

    /// Makes the field first responder. Resting, the field takes no touches (taps belong to the
    /// pill), and a field without interaction cannot become first responder, so allow it first.
    @discardableResult
    func beginEditing() -> Bool {
        textField.isUserInteractionEnabled = true
        return textField.becomeFirstResponder()
    }

    /// Collapsed, only the tap and the bar's swipe begin, of which `TabSwipe` lets the push alone through: no
    /// hold (the context menu's and any later gesture's recognizers are turned away here, in one place).
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // A tap or hold on Reload is the glyph's own (its action, its menu), never the pill's
        // search or page sheet. A swipe that starts there is still the bar's.
        if gestureRecognizer.view === self, gestureRecognizer is UITapGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer,
           let reloadButton, reloadButton.isUserInteractionEnabled,
           reloadButton.bounds.contains(gestureRecognizer.location(in: reloadButton)) {
            return false
        }
        // The Messages, Listen, Site Comments and Page Appearance glyphs' taps are their own too,
        // and so is a hold there: at the accessibility sizes it shows the glyph in the large
        // content viewer, never the page sheet under it.
        for glyph in [messagesButton, listenButton, commentsButton, packageButton, darkPagesButton] {
            if gestureRecognizer.view === self, gestureRecognizer is UITapGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer,
               let glyph, !glyph.isHidden, glyph.isUserInteractionEnabled, glyph.bounds.contains(gestureRecognizer.location(in: glyph)) {
                return false
            }
        }
        guard isCompact, !isEditing else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        return gestureRecognizer.view === self && (gestureRecognizer is UITapGestureRecognizer || gestureRecognizer.name == TabSwipe.panName)
    }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard !isEditing else { return }
        let drawn = drawnBounds
        if drawn.width > 0 { touched = min(max((tap.location(in: self).x - drawn.minX) / drawn.width, 0), 1) }
        onTap()
        // A tap that only brought the bar back opened no field.
        touched = nil
    }

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, !isEditing, !isCompact else { return }
        // On the pill's window, where the finger is (haptics plan, §4.1).
        Haptic.threshold.play(in: self, at: press.location(in: self))
        onLongPress()
    }
}

/// The pill's Reload: its long press's menu opening is an interaction of its own (signpost).
/// The resting host's label. Where its text is wider than its room it never cuts with an
/// ellipsis: the text is drawn smaller, down to `FixedChoices.pillHostMinimumScale`, and if it
/// is still too wide the host keeps its end and its head fades at the leading edge, behind the
/// lead (the private mark and word, a lead's symbol), which stays whole. The host is the last
/// `hostLength` UTF-16 units of the text; nil, the label is a plain one (the placeholder).
/// Chrome on Android, Firefox and Brave mark the cut the same way (docs/research/url-display.md).
final class HostLabel: UILabel {
    /// Called when what the label draws changes (its text, font or host): the pill's small-pill
    /// drawing follows it (`AddressPill.hostDrawingChanged`).
    var onDrawingChange: (() -> Void)?
    /// Called at each layout of the label (a new text, host or width all ask for one), and when it moves.
    var onLayout: (() -> Void)?

    override var center: CGPoint {
        didSet { if center != oldValue { onLayout?() } }
    }

    /// Called when a trait changed the line's pixels: a label never shown itself (the small
    /// pill's shared line, copied into `HostReveal`) has its copy made again through it.
    var onTraitRedraw: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        watchTraits()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        watchTraits()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { syncDisplayScale(forceRedraw: false) }
    }

    /// Every trait that changes the line's pixels draws it again: it is this label's own drawing
    /// (`Canvas`), not UIKit's, so nothing else would (and a copy of it, `snapshot`, follows).
    /// A new screen's scale (a window moved to another display) is the label's scale and theirs.
    private func watchTraits() {
        let traits: [UITrait] = [
            UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitLegibilityWeight.self,
            UITraitPreferredContentSizeCategory.self, UITraitDisplayScale.self, UITraitDisplayGamut.self, UITraitUserInterfaceLevel.self,
            PrivateLook.self,
        ]
        registerForTraitChanges(traits) { (label: HostLabel, _) in
            label.syncDisplayScale(forceRedraw: true)
            label.onTraitRedraw?()
        }
    }

    /// Syncs `contentScaleFactor` to the trait collection's display scale, clearing cached
    /// drawings and asking to draw again when the scale changes (or always when `forceRedraw`).
    private func syncDisplayScale(forceRedraw: Bool) {
        let scale = traitCollection.displayScale
        let scaleChanged = scale > 0 && contentScaleFactor != scale
        if scaleChanged {
            contentScaleFactor = scale
            invalidateIntrinsicContentSize()
        }
        guard scaleChanged || forceRedraw else { return }
        lastFit = nil
        lastShape = nil
        partText = nil
        setNeedsDisplay()
    }

    var hostLength: Int? {
        didSet {
            guard hostLength != oldValue else { return }
            lastFit = nil
            setNeedsDisplay()
            setNeedsLayout()
            onDrawingChange?()
        }
    }

    override var attributedText: NSAttributedString? {
        didSet {
            lastFit = nil
            setNeedsLayout()
            onDrawingChange?()
        }
    }

    override var font: UIFont! {
        didSet {
            lastFit = nil
            onDrawingChange?()
        }
    }

    /// How far the drawn text ends before the label's trailing edge: a text drawn whole is
    /// centred in the label (`drawText`); a faded one ends at the label's end.
    var drawnTrailingInset: CGFloat {
        guard let drawing, !drawing.fades else { return 0 }
        return bounds.width - (drawing.centredOrigin(in: bounds.width) + drawing.inkWidth)
    }

    /// The drawn text's baseline below the label's middle (0 for a plain label, which UIKit draws).
    var drawnBaselineOffset: CGFloat {
        guard let drawing else { return 0 }
        return drawing.origin(height: drawing.height, in: bounds.height) + drawing.baseline - bounds.height / 2
    }

    /// Which characters of its text the label draws: all, or only those before or from a
    /// character index (`canSplit`). The others are drawn clear: the line is set the same way (a
    /// colour does not change its shaping), so two labels that split a text between them draw
    /// every glyph once, each glyph whole, wherever the letters touch. The small pill's
    /// crossover draws what the two drawings share once, so it never doubles; only the parts
    /// that differ cross over (`AddressPill.applyHostWidening`).
    enum Part: Equatable {
        case whole
        case before(Int)
        case from(Int)
    }

    var part: Part = .whole {
        didSet {
            guard part != oldValue else { return }
            partText = nil
            setNeedsDisplay()
        }
    }
    /// The drawing's text with the characters outside `part` clear, made once per part and text.
    private var partText: (whole: NSAttributedString, shown: NSAttributedString)?

    /// Draws the line plain: its host from the end, whole, neither cut nor faded (`Look.plain`).
    /// The small pill's shared host is drawn so once as the widening starts, and shown through
    /// `HostReveal`, whose strips fade its head at the glass's leading edge frame by frame.
    var drawsPlain = false {
        didSet {
            guard drawsPlain != oldValue else { return }
            setNeedsDisplay()
        }
    }

    /// Counts the label's drawings, so a copy of its pixels (`snapshot`) is made again only when
    /// it drew again (a new text, width or trait), never per frame.
    private(set) var drawGeneration = 0

    /// The label's pixels as it draws them, by its one rasterizer (`Canvas`), on the pixels its
    /// own drawing lies on: an image a whole number of pixels, centred on the label as its
    /// backing is (`contentMode` centre: a label 20.33 points tall at 2x has 41 rows, a sixth of
    /// a point above and below), and that image's frame in the label's points.
    func snapshot() -> (image: CGImage, frame: CGRect)? {
        let scale = contentScaleFactor
        guard bounds.width > 0, bounds.height > 0, scale > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let size = CGSize(width: ceil(bounds.width * scale - 0.001) / scale, height: ceil(bounds.height * scale - 0.001) / scale)
        let inset = CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2)
        var made: CGImage?
        traitCollection.performAsCurrent {
            made = UIGraphicsImageRenderer(size: size, format: format).image { context in
                context.cgContext.translateBy(x: inset.x, y: inset.y)
                drawLine()
            }.cgImage
        }
        return made.map { ($0, CGRect(origin: CGPoint(x: -inset.x, y: -inset.y), size: size)) }
    }

    #if DEBUG
    /// Draws the line plain (the tests' reference for a head).
    var plainLineForTest: Bool {
        get { drawsPlain }
        set { drawsPlain = newValue }
    }
    #endif

    private func shown(_ text: NSAttributedString) -> NSAttributedString {
        let hidden: NSRange
        switch part {
        case .whole: return text
        case .before(let index): hidden = NSRange(location: min(index, text.length), length: text.length - min(index, text.length))
        case .from(let index): hidden = NSRange(location: 0, length: min(max(0, index), text.length))
        }
        if let partText, partText.whole === text { return partText.shown }
        let result = NSMutableAttributedString(attributedString: text)
        result.addAttribute(.foregroundColor, value: UIColor.clear, range: hidden)
        // An attachment (a lead's symbol) keeps its image's colours whatever the text's colour:
        // one laid out by the attachment itself and drawn clear, so its size, its baseline and
        // the line stay exactly as they are. (A copy of a symbol's image drawn clear was set
        // narrower than the symbol, which moved the rest of the line.)
        result.enumerateAttribute(.attachment, in: hidden) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            result.addAttribute(.attachment, value: HiddenAttachment(attachment), range: range)
        }
        partText = (text, result)
        return result
    }

    /// How the text is drawn: at which size, how wide the lead before the host is, and whether
    /// the host's head has to fade. `text` is the text at its full size, drawn scaled by `scale`:
    /// the same letters, spacing and kerning as at full size, so a full-size drawing scaled the
    /// same lies exactly on it (the small pill's crossover).
    struct Fit {
        let text: NSAttributedString
        /// The room the drawing takes, whole points.
        let width: CGFloat
        /// The drawn text's own width: where its last letter ends, which the small pill's drawing
        /// lines up with to the fraction of a point.
        let inkWidth: CGFloat
        /// The drawn text's height, and its baseline below its top.
        let height: CGFloat
        let baseline: CGFloat
        let leadWidth: CGFloat
        let scale: CGFloat
        let fades: Bool
        /// The text's width at its full size.
        let natural: CGFloat

        /// Where a whole drawing starts, centred in `room` on a whole point.
        func centredOrigin(in room: CGFloat) -> CGFloat { origin(height: width, in: room) }
        /// Where a drawing `height` long starts, centred in `room` on a whole point.
        func origin(height: CGFloat, in room: CGFloat) -> CGFloat { ((room - height) / 2).rounded() }
    }

    /// How the text is drawn where it is too wide (smaller, or faded at its head); nil where it
    /// fits as it is, or the label is a plain one.
    var fit: Fit? {
        guard let drawing, drawing.scale < 1 || drawing.fades else { return nil }
        return drawing
    }

    /// What the label draws: its fit, or the text at its size where it fits. A host's label
    /// always draws its own text, so the small pill's crossover can line two drawings up exactly
    /// and draw a part of each. Nil for a plain label (a search's words), which UIKit draws.
    /// Measured once per text and width.
    var drawing: Fit? {
        let room = bounds.width
        if let last = lastFit, last.room == room { return last.fit }
        let fit = makeFit(room: room)
        lastFit = (room, fit)
        return fit
    }
    private var lastFit: (room: CGFloat, fit: Fit?)?

    /// Where the drawn line starts, in the label's points: centred where it is whole, its end at
    /// the label's end where its head fades (`drawText`).
    var lineOrigin: CGFloat {
        guard let drawing else { return 0 }
        return drawing.fades ? bounds.width - drawing.inkWidth : drawing.centredOrigin(in: bounds.width)
    }

    /// Where, in the label's own points, the drawn line's character `index` starts (its caret in
    /// the line as drawn, ligatures, kerning and a symbol's width included: the text system's
    /// own layout, which draws it; Core Text sets an attachment with no width).
    func caretX(_ index: Int) -> CGFloat? {
        guard let drawing, index >= 0, index <= drawing.text.length else { return nil }
        let storage = NSTextStorage(attributedString: drawing.text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let x: CGFloat
        if index == drawing.text.length {
            x = layout.usedRect(for: container).maxX
        } else {
            x = layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: index)).x
        }
        return lineOrigin + x * drawing.scale
    }

    /// Whether the label's line can be split before character `index` between two labels
    /// (`part`): at its start, or between whole glyphs: never inside a composed character (an
    /// accent, an emoji) or a glyph that sets several characters (a ligature such as "fi"),
    /// which one colour draws whole.
    func canSplit(at index: Int) -> Bool {
        guard let text = attributedText, index >= 0, index < text.length else { return false }
        guard index > 0 else { return true }
        guard (text.string as NSString).rangeOfComposedCharacterSequence(at: index).location == index,
              let shape = lineShape else { return false }
        return shape.glyphStarts.contains(index)
    }

    /// Whether the suffix from `start` (UTF-16 units) is wholly left-to-right and starts visually
    /// at its logical start, with nothing from the lead laid out after it (`AddressPill.findHostShare`).
    func isLeftToRightShare(from start: Int) -> Bool {
        guard let text = attributedText, start >= 0, start < text.length, let shape = lineShape else { return false }
        let suffix = (text.string as NSString).substring(from: start)
        for scalar in suffix.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x200F, 0x202A...0x202E, 0x2066...0x2069:
                return false
            default:
                break
            }
        }
        var sawShared = false
        var lastSharedEnd = start
        for run in CTLineGetGlyphRuns(shape.line) as? [CTRun] ?? [] {
            let range = CTRunGetStringRange(run)
            guard range.length > 0 else { continue }
            let runEnd = range.location + range.length
            if runEnd <= start {
                // A lead run laid out visually to the right of the shared run (an RTL line).
                if sawShared { return false }
                continue
            }
            if CTRunGetStatus(run).contains(.rightToLeft) { return false }
            let overlapStart = max(range.location, start)
            if overlapStart < lastSharedEnd { return false }
            lastSharedEnd = runEnd
            sawShared = true
        }
        guard sawShared else { return false }
        let startOffset = CTLineGetOffsetForStringIndex(shape.line, start, nil)
        let endOffset = CTLineGetOffsetForStringIndex(shape.line, text.length, nil)
        guard endOffset > startOffset else { return false }
        var firstLogicalX: CGFloat?
        var minSharedX = CGFloat.greatestFiniteMagnitude
        for glyph in shape.glyphs where glyph.index >= start {
            if firstLogicalX == nil { firstLogicalX = glyph.x }
            if glyph.x < minSharedX { minSharedX = glyph.x }
        }
        guard let firstLogicalX, minSharedX >= firstLogicalX - 1 else { return false }
        return true
    }

    /// Whether two labels' lines set their last `count` characters alike: the same glyphs at the
    /// same places from the line's end (full size), so their drawings, ends together, lie on each
    /// other there.
    static func setAlike(_ a: HostLabel, _ b: HostLabel, last count: Int) -> Bool {
        guard let shapeA = a.lineShape, let shapeB = b.lineShape, let lengthA = a.attributedText?.length,
              let lengthB = b.attributedText?.length, count > 0, count <= lengthA, count <= lengthB else { return false }
        func end(_ shape: LineShape, from start: Int) -> [LineShape.Glyph] {
            shape.glyphs.filter { $0.index >= start }.map { .init(index: $0.index - start, glyph: $0.glyph, x: $0.x - shape.width) }
        }
        let endA = end(shapeA, from: lengthA - count), endB = end(shapeB, from: lengthB - count)
        return endA.count == endB.count && zip(endA, endB).allSatisfy { $0.index == $1.index && $0.glyph == $1.glyph && abs($0.x - $1.x) < 0.01 }
    }

    /// The label's text set as one line at its full size: its glyphs, where each starts, and
    /// the characters each sets. Made once per text and font.
    struct LineShape {
        struct Glyph {
            /// The first character the glyph sets.
            let index: Int
            let glyph: CGGlyph
            let x: CGFloat
        }
        let line: CTLine
        let width: CGFloat
        let glyphs: [Glyph]
        let glyphStarts: Set<Int>
    }

    var lineShape: LineShape? {
        guard let text = attributedText, text.length > 0 else { return nil }
        if let last = lastShape, last.text === text, last.font == font { return last.shape }
        let line = CTLineCreateWithAttributedString(scaled(text, by: 1))
        var glyphs: [LineShape.Glyph] = []
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var indices = [CFIndex](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var ids = [CGGlyph](repeating: 0, count: count)
            let all = CFRange(location: 0, length: count)
            CTRunGetStringIndices(run, all, &indices)
            CTRunGetPositions(run, all, &positions)
            CTRunGetGlyphs(run, all, &ids)
            for i in 0..<count { glyphs.append(.init(index: indices[i], glyph: ids[i], x: positions[i].x)) }
        }
        glyphs.sort { ($0.index, $0.x) < ($1.index, $1.x) }
        let shape = LineShape(line: line, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), glyphs: glyphs,
                              glyphStarts: Set(glyphs.map(\.index)))
        lastShape = (text, font, shape)
        return shape
    }
    private var lastShape: (text: NSAttributedString, font: UIFont?, shape: LineShape)?

    private func makeFit(room: CGFloat) -> Fit? {
        guard let hostLength, let text = attributedText, text.length > 0, room > 0 else { return nil }
        func measure() -> Fit {
            let whole = scaled(text, by: 1)
            let natural = whole.size().width
            let line = Self.line(of: whole)
            let leadLength = max(0, text.length - hostLength)
            func leadWidth(_ scale: CGFloat) -> CGFloat {
                leadLength > 0 ? ceil(whole.attributedSubstring(from: NSRange(location: 0, length: leadLength)).size().width * scale) : 0
            }
            guard ceil(natural) > ceil(room) + 0.5 else {
                return Fit(text: whole, width: ceil(natural), inkWidth: natural, height: line.height, baseline: line.baseline,
                           leadWidth: leadWidth(1), scale: 1, fades: false, natural: natural)
            }
            let least = CGFloat(FixedChoices.pillHostMinimumScale)
            // The full-size text drawn scaled (`drawText`), so its width is exactly proportional:
            // the largest hundredth that fits, at least the smallest size.
            var scale = max(least, (room / natural * 100).rounded(.down) / 100)
            while ceil(natural * scale) > ceil(room) + 0.5, scale > least {
                scale = max(least, ((scale - 0.01) * 100).rounded() / 100)
            }
            let width = ceil(natural * scale)
            return Fit(text: whole, width: width, inkWidth: natural * scale, height: line.height * scale, baseline: line.baseline * scale,
                       leadWidth: leadWidth(scale), scale: scale, fades: width > ceil(room) + 0.5, natural: natural)
        }
        guard window != nil && traitCollection.displayScale > 0 else { return measure() }
        var fit: Fit?
        traitCollection.performAsCurrent { fit = measure() }
        return fit
    }

    /// One line of `text` as `draw(at:)` sets it: its height as UIKit measures it (the height a
    /// label centres, so a line drawn here lies where a stock label draws it), and its baseline
    /// below its top (the line's tallest font or symbol sets both). The layout's line fragment is
    /// taller than that by the space it keeps below the text: centring the fragment drew the line
    /// a point above a stock label's.
    private static func line(of text: NSAttributedString) -> (height: CGFloat, baseline: CGFloat) {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        guard layout.numberOfGlyphs > 0 else { return (text.size().height, 0) }
        return (text.size().height, layout.location(forGlyphAt: layout.numberOfGlyphs - 1).y)
    }

    /// `text` with every font given (the label's where a range has none) at `scale` of its size.
    private func scaled(_ text: NSAttributedString, by scale: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let base = font ?? .preferredFont(forTextStyle: .body)
        result.enumerateAttribute(.font, in: NSRange(location: 0, length: result.length)) { value, range, _ in
            let font = value as? UIFont ?? base
            result.addAttribute(.font, value: scale == 1 ? font : font.withSize(font.pointSize * scale), range: range)
        }
        return result
    }

    private var laidOutSize = CGSize.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        // The pill keeps the label's drawing through its morph (`contentMode`): a new width
        // needs a new drawing only here, where the fit depends on it.
        if bounds.size != laidOutSize {
            laidOutSize = bounds.size
            if hostLength != nil { setNeedsDisplay() }
        }
        onLayout?()
    }

    #if DEBUG
    /// How many times the label drew its text, for the tests.
    private(set) var drawCountForTest = 0
    #endif

    override func drawText(in rect: CGRect) {
        #if DEBUG
        drawCountForTest += 1
        #endif
        drawGeneration += 1
        guard drawing != nil else { return super.drawText(in: rect) }
        drawLine()
    }

    /// The line on the current context: its own look, or plain (`drawsPlain`), by `Canvas`.
    private func drawLine() {
        guard let fit = drawing, let context = UIGraphicsGetCurrentContext(), let canvas = Canvas(label: self, target: context),
              let pixels = canvas.render({ drawLine(fit, in: $0, look: drawsPlain ? .plain : .own) }) else { return }
        canvas.put(pixels, in: context)
    }

    /// The pixels of a context a host label (or a drawing laid exactly on it) draws into, and the
    /// one way its line becomes them: `drawLine` into a bitmap of those very pixels, through the
    /// context's own mapping from points to pixels, copied onto them one for one. The line at
    /// rest, in motion, and both looks of a faded head all come from it, so no two drawings of
    /// one line can lie a fraction of a pixel apart: there is one rasterizer, and its pixels are
    /// never resampled on the way in.
    struct Canvas {
        /// The target's pixels the label covers, and its mapping from the label's points to them.
        let box: CGRect
        let device: CGAffineTransform
        let width: Int
        let height: Int
        let space: CGColorSpace
        /// How the target resamples images (an emoji's glyphs are images): the same here.
        let interpolation: CGInterpolationQuality


        init?(label: HostLabel, target: CGContext) {
            interpolation = target.interpolationQuality
            // The context's CTM: a bitmap's own mapping, rows from the bottom, as a bitmap of our
            // own has. A layer's backing reports a device space flipped from it by a whole number
            // of rows (`userSpaceToDeviceSpaceTransform`), the same pixels the other way up; a
            // canvas built on that one drew the line upside down and put it back 1.5 points high.
            device = target.ctm
            box = label.bounds.applying(device).integral
            width = Int(box.width)
            height = Int(box.height)
            // The target's own colours where it has them (a wide-colour screen's), so nothing is
            // matched on the way in either.
            let own = target.colorSpace.flatMap { space in
                CGContext(
                    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) == nil ? nil : space
            }
            guard width > 0, height > 0, let space = own ?? CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            self.space = space
        }

        /// What `draw` draws, in the label's points, on these pixels: premultiplied RGBA rows,
        /// top first.
        func render(_ draw: (CGContext) -> Void) -> [UInt8]? {
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                // The label's points as the target maps them, from the box's corner: a whole
                // number of pixels apart, so every edge falls where it falls in the target.
                context.translateBy(x: -box.minX, y: -box.minY)
                context.concatenate(device)
                context.interpolationQuality = interpolation
                UIGraphicsPushContext(context)
                draw(context)
                UIGraphicsPopContext()
                return true
            }
            return drawn ? pixels : nil
        }

        /// How many columns, from the left, lie before `x` in the label's points (rounded out).
        func columns(before x: CGFloat) -> Int {
            min(width, max(0, Int((CGPoint(x: x, y: 0).applying(device).x - box.minX).rounded(.up))))
        }

        /// `pixels` back on the target's own, one for one.
        func put(_ pixels: [UInt8], in target: CGContext) {
            guard let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let image = CGImage(
                      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                      space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                      decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  ) else { return }
            target.saveGState()
            target.concatenate(device.inverted())
            target.interpolationQuality = .none
            target.draw(image, in: box)
            target.restoreGState()
        }
    }

    /// Which way the line is drawn: as the label shows it (`own`), or with no cut or fade over
    /// its host (`plain`).
    enum Look {
        case own
        case plain
    }

    private func drawLine(_ fit: Fit, in context: CGContext, look: Look) {
        let text = shown(fit.text)
        let y = fit.origin(height: fit.height, in: bounds.height)
        // The full-size text, scaled from its origin at `x`.
        func draw(at x: CGFloat) {
            context.saveGState()
            context.translateBy(x: x, y: y)
            context.scaleBy(x: fit.scale, y: fit.scale)
            text.draw(at: .zero)
            context.restoreGState()
        }
        let colors = [UIColor.clear.cgColor, UIColor.black.cgColor] as CFArray
        // A fade drawn into the drawing itself: clear before `start`, whole from `end`. Not a mask
        // on the layer, which moves with the bar's collapse (`docs/ui-motion.md`: no masks on
        // moving content).
        func fade(from start: CGFloat, to end: CGFloat) {
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) else { return }
            context.saveGState()
            context.setBlendMode(.destinationIn)
            context.drawLinearGradient(
                gradient, start: CGPoint(x: start, y: 0), end: CGPoint(x: max(end, start + 0.01), y: 0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            context.restoreGState()
        }
        guard fit.fades else {
            // Whole (at its size, or smaller): centred in the room it fits.
            draw(at: fit.centredOrigin(in: bounds.width))
            return
        }
        guard look == .own else {
            // Plain: the host from the end, its head neither cut nor faded (the lead, drawn
            // apart, left out: only a shared host is drawn this way).
            draw(at: bounds.width - fit.inkWidth)
            return
        }
        // The same text twice, so both parts share a baseline: from its start for the lead, and
        // from its end for the host, each clipped to its side. A host is always left to right. Its
        // last letter ends at the label's end exactly (`drawnTrailingInset` 0). The host's head
        // fades: clear at its cut edge, whole a fade's width on.
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: 0, width: fit.leadWidth, height: bounds.height))
        draw(at: 0)
        context.restoreGState()
        context.saveGState()
        context.clip(to: CGRect(x: fit.leadWidth, y: 0, width: max(0, bounds.width - fit.leadWidth), height: bounds.height))
        draw(at: bounds.width - fit.inkWidth)
        fade(from: fit.leadWidth, to: fit.leadWidth + CGFloat(FixedChoices.pillHostFadeWidth))
        context.restoreGState()
    }
}

/// An attachment laid out exactly as another (its bounds asked of it) and drawn clear: the part
/// of a line a host label does not draw (`HostLabel.Part`).
nonisolated private final class HiddenAttachment: NSTextAttachment {
    private let original: NSTextAttachment

    init(_ original: NSTextAttachment) {
        self.original = original
        super.init(data: nil, ofType: nil)
        image = original.image
        bounds = original.bounds
    }

    required init?(coder: NSCoder) { fatalError() }

    override func attachmentBounds(
        for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect, glyphPosition position: CGPoint, characterIndex charIndex: Int
    ) -> CGRect {
        original.attachmentBounds(for: textContainer, proposedLineFragment: lineFrag, glyphPosition: position, characterIndex: charIndex)
    }

    override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation, textContainer: NSTextContainer?,
        proposedLineFragment: CGRect, position: CGPoint
    ) -> CGRect {
        original.attachmentBounds(
            for: attributes, location: location, textContainer: textContainer, proposedLineFragment: proposedLineFragment, position: position
        )
    }

    override func image(forBounds imageBounds: CGRect, textContainer: NSTextContainer?, characterIndex charIndex: Int) -> UIImage? {
        Self.clear()
    }

    override func image(
        for bounds: CGRect, attributes: [NSAttributedString.Key: Any], location: any NSTextLocation, textContainer: NSTextContainer?
    ) -> UIImage? {
        Self.clear()
    }

    /// One clear pixel: drawn into the attachment's bounds, nothing.
    private static func clear() -> UIImage? {
        guard let context = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else { return nil }
        return UIImage(cgImage: image)
    }
}

/// The small pill's shared host through the widening, drawn once and revealed at the glass's
/// leading edge (`AddressPill.applyHostWidening`): one image of the line drawn plain (its host
/// from the end, whole; `HostLabel.snapshot`), shown through strips of that image a point wide
/// over the head and one strip for the rest. The fade is the strips' opacities, a step a point
/// wide (a thirty-sixth of the fade's 18 pt at most off a smooth ramp), so it moves with the
/// glass while only opacities change: nothing draws per frame and nothing is masked
/// (`docs/ui-motion.md`). The strips tile the image on its own pixels (their edges fall between
/// its pixels, and a layer's edges are not antialiased), so every pixel of the host is drawn once.
final class HostReveal: UIView {
    /// The strips over the head, in this view's points (the label's), and the strip past them.
    private var strips: [(layer: CALayer, mid: CGFloat)] = []
    private let rest = CALayer()
    /// The image the strips show, its frame in this view's points, and its scale.
    private var image: (image: CGImage, frame: CGRect, scale: CGFloat)?
    /// The label drawing the generation the image was made from (`HostLabel.drawGeneration`).
    private(set) var source: (label: ObjectIdentifier, generation: Int, from: CGFloat, to: CGFloat)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.addSublayer(rest)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Shows `label`'s pixels: strips from `from` to `to` (its points, whole pixels apart), the
    /// rest past them in one. Made as the widening starts, and again only if the label drew again.
    func load(_ label: HostLabel, from: CGFloat, to: CGFloat) {
        guard let (image, frame) = label.snapshot() else { return }
        self.image = (image, frame, label.contentScaleFactor)
        source = (ObjectIdentifier(label), label.drawGeneration, from, to)
        #if DEBUG
        loadsForTest += 1
        #endif
        let scale = label.contentScaleFactor
        // On the image's pixel grid: each strip's edges between whole pixels.
        func px(_ x: CGFloat) -> CGFloat { min(max(0, ((x - frame.minX) * scale).rounded()), CGFloat(image.width)) }
        let first = px(from), last = max(first, px(to))
        let step = max(1, (scale * CGFloat(FixedChoices.pillHostRevealStrip)).rounded())
        var edges: [CGFloat] = []
        var x = first
        while x < last {
            edges.append(x)
            x += step
        }
        edges.append(last)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (old, _) in strips { old.removeFromSuperlayer() }
        strips = []
        func strip(_ layer: CALayer, from a: CGFloat, to b: CGFloat) {
            layer.contents = image
            layer.contentsScale = scale
            layer.frame = CGRect(x: frame.minX + a / scale, y: frame.minY, width: (b - a) / scale, height: frame.height)
            layer.contentsRect = CGRect(x: a / CGFloat(image.width), y: 0, width: (b - a) / CGFloat(image.width), height: 1)
            layer.allowsEdgeAntialiasing = false
        }
        for (a, b) in zip(edges, edges.dropFirst()) where b > a {
            let layer = CALayer()
            strip(layer, from: a, to: b)
            self.layer.insertSublayer(layer, below: rest)
            strips.append((layer, frame.minX + (a + b) / 2 / scale))
        }
        strip(rest, from: last, to: CGFloat(image.width))
        // The image's head before `from` (a lead the label leaves clear) shows nothing.
        CATransaction.commit()
    }

    /// Each strip's opacity, from the shown share of its middle (this view's points).
    func reveal(_ shown: (CGFloat) -> CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, mid) in strips {
            let alpha = Float(min(max(shown(mid), 0), 1))
            if layer.opacity != alpha { layer.opacity = alpha }
        }
        CATransaction.commit()
    }

    #if DEBUG
    /// The strips as one image with each strip's opacity applied to its columns, shown in one
    /// layer instead of the strips: what the strips show where they tile the image's pixels, as
    /// the screen's compositor draws them (its layer edges are not antialiased). A software
    /// render (`CALayer.render(in:)`, the tests') antialiases every layer's edges, which would
    /// blend each strip's edge columns twice.
    var compositedForTest = false {
        didSet {
            guard compositedForTest != oldValue else { return }
            composite.removeFromSuperlayer()
            for (layer, _) in strips { layer.isHidden = compositedForTest }
            rest.isHidden = compositedForTest
            // Before the first strip (a lead the line leaves clear) nothing shows.
            let head = (image?.frame.minX ?? 0, strips.first?.layer.frame.minX ?? rest.frame.minX, Float(0))
            guard compositedForTest, let image, let baked = Self.baked(image.image, opacities: [head] + strips.map {
                ($0.layer.frame.minX, $0.layer.frame.maxX, $0.layer.opacity)
            }, frame: image.frame, scale: image.scale) else { return }
            composite.contents = baked
            composite.contentsScale = image.scale
            composite.frame = image.frame
            layer.addSublayer(composite)
        }
    }
    private let composite = CALayer()

    /// `image` with the columns between each span's ends (this view's points) at its opacity.
    private static func baked(_ image: CGImage, opacities: [(CGFloat, CGFloat, Float)], frame: CGRect, scale: CGFloat) -> CGImage? {
        let w = image.width, h = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for (a, b, opacity) in opacities {
            let from = max(0, Int(((a - frame.minX) * scale).rounded())), to = min(w, Int(((b - frame.minX) * scale).rounded()))
            guard from < to else { continue }
            for y in 0..<h {
                for x in from..<to {
                    for c in 0..<4 { pixels[(y * w + x) * 4 + c] = UInt8((Float(pixels[(y * w + x) * 4 + c]) * opacity).rounded()) }
                }
            }
        }
        return context.makeImage()
    }

    private(set) var loadsForTest = 0
    var scaleForTest: CGFloat { strips.first?.layer.contentsScale ?? rest.contentsScale }
    /// The strips' opacities, first to last, and the rest's.
    var opacitiesForTest: [Float] { strips.map(\.layer.opacity) + [rest.opacity] }
    #endif
}

private final class ReloadButton: MenuReportingButton {
    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        Signposts.signposter.emitEvent(Signposts.reload, "pill menu")
    }
}

/// The pill's field. Escape on a hardware keyboard is the field's own key (the text system takes
/// it before any key command up the responder chain), so it is caught here, with the other keys
/// an inline completion answers.
///
/// An inline completion is drawn, never typed: a label right after the text, in the selection's
/// colors, with the caret hidden, while the field's text stays exactly what the user typed. Setting
/// the text while the keyboard types put UIKit's input out of step under fast typing
/// (docs/decisions.md, "Address focus": letters went missing), so the field never does.
private final class AddressField: UITextField, InlineCompletionField {
    var onEscape: () -> Void = {}
    var onDeleteBackward: () -> Bool = { false }
    var onCompletionKey: (InlineCompletionKey) -> Bool = { _ in false }
    var onCompletionUndrawable: () -> Void = {}
    private(set) var isPasting = false
    /// The glass's height: where it is taller than the field, touches above and below still are the field's.
    var touchHeight: CGFloat = 0
    /// The pill hides the caret while the sheet grows (`holdSelectionHighlight`).
    var holdsCaret = false {
        didSet { applyCaret() }
    }
    private var completion: String?
    /// The drawn completion's identifier in an isolated test run.
    static let completionIdentifier = "addressCompletion"
    /// Where the completion is drawn, over the glass the field sits in (the pill); the field
    /// itself without one.
    weak var completionHost: UIView?
    var showsCompletion: Bool { completion != nil }
    /// Not drawn for now (the pill morphing with the sheet), still the completion.
    var completionPaused = false {
        didSet {
            guard completion != nil else { return }
            completionLabel.isHidden = completionPaused
            // Back at rest: placed again after the text, wherever the field now is.
            if !completionPaused { setNeedsLayout() }
        }
    }
    private lazy var completionLabel: UILabel = {
        let label = UILabel()
        // VoiceOver hears a new completion announced whole (`InlineCompletionController`), never
        // this fragment. An isolated test run sees it as drawn, so a UI test waits for it instead
        // of guessing when the keystroke's rows arrive (InlineCompletionTests).
        label.isAccessibilityElement = TestIsolation.isActive
        if TestIsolation.isActive { label.accessibilityIdentifier = Self.completionIdentifier }
        // Cut short with an ellipsis, never silently: an address cut off looks finished.
        label.lineBreakMode = .byTruncatingTail
        label.isUserInteractionEnabled = false
        label.isHidden = true
        (completionHost ?? self).addSubview(label)
        return label
    }()

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event)
            || bounds.insetBy(dx: 0, dy: min(0, (bounds.height - touchHeight) / 2)).contains(point)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Marked text (an input method composing): every key is the input method's.
        guard markedTextRange == nil else { return super.pressesBegan(presses, with: event) }
        if completion != nil, presses.count == 1, let key = presses.first?.key,
           let action = InlineCompletionKey.action(for: key.keyCode, modifiers: key.modifierFlags),
           onCompletionKey(action) {
            takenPresses.formUnion(presses)
            return
        }
        if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
            onEscape()
            return
        }
        super.pressesBegan(presses, with: event)
    }

    /// Presses the completion took: their end is theirs too, so UIKit never sees a key end
    /// that it never saw begin (its own key handling would stall on it).
    private var takenPresses: Set<UIPress> = []

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.subtracting(takenPresses)
        takenPresses.subtract(presses)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.subtracting(takenPresses)
        takenPresses.subtract(presses)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    override func deleteBackward() {
        if onDeleteBackward() { return }
        super.deleteBackward()
    }

    override func paste(_ sender: Any?) {
        isPasting = true
        defer { isPasting = false }
        super.paste(sender)
    }

    override func pasteAndMatchStyle(_ sender: Any?) {
        isPasting = true
        defer { isPasting = false }
        super.pasteAndMatchStyle(sender)
    }

    override func pasteAndGo(_ sender: Any?) {
        isPasting = true
        defer { isPasting = false }
        super.pasteAndGo(sender)
    }

    override func pasteAndSearch(_ sender: Any?) {
        isPasting = true
        defer { isPasting = false }
        super.pasteAndSearch(sender)
    }

    // MARK: The trailing options

    /// What the options take of the field's width (`FieldOptions.room`).
    private var trailingRoom: CGFloat = 0
    /// Room for the text that waits: a text longer than the field stands scrolled to its caret,
    /// and more room would move it all in one frame.
    private var heldRoom: CGFloat?
    private var heldText: String?
    /// Until then a button that leaves is still seen in the held room.
    private var heldUntil: CFTimeInterval = 0
    private var heldWidth: CGFloat = 0

    /// `leaving`: how long what gives its room away still shows there.
    func setTrailingRoom(_ room: CGFloat, after leaving: TimeInterval) {
        heldRoom = nil
        guard room != trailingRoom else { return }
        guard room < trailingRoom, isFirstResponder, !(text ?? "").isEmpty else {
            trailingRoom = room
            return setNeedsLayout()
        }
        heldRoom = room
        heldText = text
        heldUntil = CACurrentMediaTime() + leaving
        heldWidth = bounds.width
        guard leaving > 0 else { return takeRoomUnlessScrolled() }
        DispatchQueue.main.asyncAfter(deadline: .now() + leaving) { [weak self] in self?.takeRoomUnlessScrolled() }
    }

    private func takeRoomUnlessScrolled() {
        guard attributedText?.size().width ?? 0 <= textRect(forBounds: bounds).width else { return }
        takeHeldRoom()
    }

    /// The text changed: what was held back shows with it.
    func takeHeldRoomAfterEdit() {
        if text != heldText { takeHeldRoom() }
    }

    func takeHeldRoom() {
        guard let heldRoom, CACurrentMediaTime() >= heldUntil else { return }
        self.heldRoom = nil
        trailingRoom = heldRoom
        setNeedsLayout()
    }

    override func rightViewRect(forBounds bounds: CGRect) -> CGRect {
        let size = FieldOptions.size
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        return CGRect(x: isRTL ? bounds.minX : bounds.maxX - size.width, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The system's own rect up to the options that show, not up to the whole trailing view: its
    /// leading edge keeps clear of the private tab's hand.
    private func besideOptions(_ own: CGRect, _ bounds: CGRect) -> CGRect {
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let minX = isRTL ? bounds.minX + trailingRoom : own.minX
        let maxX = isRTL ? own.maxX : bounds.maxX - trailingRoom
        return CGRect(x: minX, y: own.minY, width: max(0, maxX - minX), height: own.height)
    }

    override func textRect(forBounds bounds: CGRect) -> CGRect { besideOptions(super.textRect(forBounds: bounds), bounds) }
    override func editingRect(forBounds bounds: CGRect) -> CGRect { besideOptions(super.editingRect(forBounds: bounds), bounds) }

    // MARK: InlineCompletionField

    var hasMarkedText: Bool { markedTextRange != nil }

    var isCaretAtEnd: Bool {
        guard let range = selectedTextRange, range.isEmpty else { return false }
        return compare(range.start, to: endOfDocument) == .orderedSame
    }

    var canDrawCompletion: Bool {
        guard let font, !(text ?? "").isEmpty else { return false }
        let area = editingRect(forBounds: bounds)
        let start = super.caretRect(for: beginningOfDocument)
        let end = super.caretRect(for: endOfDocument)
        // From the leading edge, unscrolled, left to right, with at least a letter's room after it.
        return abs(start.minX - area.minX) <= FixedChoices.inlineCompletionEdgeSlack && end.minX > start.minX
            && end.minX + font.pointSize <= area.maxX
    }

    func drawCompletion(_ suffix: String?) {
        guard suffix != completion else { return }
        completion = suffix
        if let suffix {
            completionLabel.text = suffix
            completionLabel.isHidden = completionPaused
            layoutCompletion()
        } else if completionLabel.superview != nil {
            completionLabel.isHidden = true
        }
        applyCaret()
    }

    func moveCaretToEnd() {
        let end = endOfDocument
        selectedTextRange = textRange(from: end, to: end)
    }

    /// The caret is hidden while the sheet grows and while a completion is drawn: the drawn text
    /// reads as selected, as a completion does in Safari.
    private func applyCaret() {
        let hidden = holdsCaret || completion != nil
        guard hidden != isCaretHidden else { return }
        isCaretHidden = hidden
        tintColor = hidden ? .clear : nil
    }

    /// Kept, not read from `tintColor`: under Increase Contrast that gives back an adjusted copy, never
    /// equal to `.clear`, so the caret stayed hidden and a selection was drawn in black.
    private var isCaretHidden = false

    private struct LayoutLog: Equatable {
        let bounds: CGRect
        let textRect: CGRect
        let editingRect: CGRect
        let placeholderRect: CGRect
        let editorFrame: CGRect?
        let editorType: String?
        let fragmentFrame: CGRect?
        let fragmentType: String?
        let fontSize: CGFloat?
        let lineHeight: CGFloat?
        let category: String
        let verticalAlignment: Int
        let transform: CGAffineTransform
        let superviewTransform: CGAffineTransform?
        let windowSize: CGSize?
        let windowSafeArea: UIEdgeInsets?
        let displayScale: CGFloat
        let windowTransform: CGAffineTransform?
        let windowContentsScale: CGFloat?
        let fieldContentsScale: CGFloat
    }
    private var lastLogged: LayoutLog?
    private weak var loggedEditor: UIView?
    private weak var loggedFragment: UIView?
    private var loggedEditorType: String?
    private var loggedFragmentType: String?
    private var logSequence = 0

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { logLayoutIfChanged(refreshSubviews: true) }
        return became
    }

    override func layoutSubviews() {
        // Another width lays the text out again anyway.
        if heldRoom != nil, bounds.width != heldWidth { takeHeldRoom() }
        super.layoutSubviews()
        if isFirstResponder { logLayoutIfChanged() }
        guard completion != nil else { return }
        if canDrawCompletion { layoutCompletion() } else { onCompletionUndrawable() }
    }

    /// Logs the field's text layout geometry (`duo` category, notice level) on focus and whenever
    /// it changes while editing, numbers and view type names only, never text or addresses.
    private func logLayoutIfChanged(refreshSubviews: Bool = false) {
        let editorValid = loggedEditor.map { $0.isDescendant(of: self) && !$0.isHidden } ?? false
        let fragmentValid = loggedFragment.map { $0.isDescendant(of: self) && !$0.isHidden } ?? false
        if refreshSubviews || !editorValid || !fragmentValid {
            let found = findTextSubviews()
            loggedEditor = found.editor?.view
            loggedEditorType = found.editor?.type
            loggedFragment = found.fragment?.view
            loggedFragmentType = found.fragment?.type
        }
        let fieldBounds = bounds
        let textRect = textRect(forBounds: fieldBounds)
        let editingRect = editingRect(forBounds: fieldBounds)
        let placeholderRect = placeholderRect(forBounds: fieldBounds)
        let editorFrame = loggedEditor.map { $0.convert($0.bounds, to: self) }
        let editorType = loggedEditor == nil ? nil : loggedEditorType
        let fragmentFrame = loggedFragment.map { $0.convert($0.bounds, to: self) }
        let fragmentType = loggedFragment == nil ? nil : loggedFragmentType
        let fontSize = font?.pointSize
        let lineHeight = font?.lineHeight
        let category = traitCollection.preferredContentSizeCategory.rawValue
        let verticalAlignment = contentVerticalAlignment.rawValue
        let fieldTransform = transform
        let superviewTransform = superview?.transform
        let windowSize = window?.bounds.size
        let windowSafeArea = window?.safeAreaInsets
        let displayScale = traitCollection.displayScale
        let windowTransform = window?.transform
        let windowContentsScale = window?.layer.contentsScale
        let fieldContentsScale = layer.contentsScale
        let snapshot = LayoutLog(
            bounds: fieldBounds, textRect: textRect, editingRect: editingRect, placeholderRect: placeholderRect,
            editorFrame: editorFrame, editorType: editorType, fragmentFrame: fragmentFrame, fragmentType: fragmentType,
            fontSize: fontSize, lineHeight: lineHeight, category: category, verticalAlignment: verticalAlignment,
            transform: fieldTransform, superviewTransform: superviewTransform,
            windowSize: windowSize, windowSafeArea: windowSafeArea,
            displayScale: displayScale, windowTransform: windowTransform,
            windowContentsScale: windowContentsScale, fieldContentsScale: fieldContentsScale
        )
        if snapshot == lastLogged { return }
        lastLogged = snapshot
        logSequence += 1
        let seq = logSequence
        Task.detached(priority: .utility) {
            func rect(_ r: CGRect?) -> String {
                guard let r else { return "none" }
                return String(format: "%.1f,%.1f %.1fx%.1f", r.minX, r.minY, r.width, r.height)
            }
            func num(_ value: CGFloat?) -> String {
                guard let value else { return "none" }
                return String(format: "%.1f", value)
            }
            func size(_ s: CGSize?) -> String {
                guard let s else { return "none" }
                return String(format: "%.1fx%.1f", s.width, s.height)
            }
            func insets(_ i: UIEdgeInsets?) -> String {
                guard let i else { return "none" }
                return String(format: "%.1f,%.1f,%.1f,%.1f", i.top, i.left, i.bottom, i.right)
            }
            func xform(_ t: CGAffineTransform?) -> String {
                guard let t else { return "none" }
                if t == .identity { return "id" }
                return String(format: "[%.3f,%.3f,%.3f,%.3f %.1f,%.1f]", t.a, t.b, t.c, t.d, t.tx, t.ty)
            }
            func subview(_ frame: CGRect?, _ typeName: String?) -> String {
                guard let frame else { return "none" }
                return "\(typeName ?? "?") \(rect(frame))"
            }
            DuoUIState.logger.notice("""
                field #\(seq, privacy: .public): bounds \(rect(fieldBounds), privacy: .public) \
                text \(rect(textRect), privacy: .public) \
                edit \(rect(editingRect), privacy: .public) \
                placeholder \(rect(placeholderRect), privacy: .public) \
                editor \(subview(editorFrame, editorType), privacy: .public) \
                frag \(subview(fragmentFrame, fragmentType), privacy: .public) \
                font \(num(fontSize), privacy: .public)/\(num(lineHeight), privacy: .public) \
                cat \(category, privacy: .public) \
                valign \(verticalAlignment, privacy: .public) \
                xf \(xform(fieldTransform), privacy: .public) \
                sxf \(xform(superviewTransform), privacy: .public) \
                win \(size(windowSize), privacy: .public) \
                safe \(insets(windowSafeArea), privacy: .public) \
                scale \(num(displayScale), privacy: .public) \
                wxf \(xform(windowTransform), privacy: .public) \
                wcs \(num(windowContentsScale), privacy: .public) \
                fcs \(num(fieldContentsScale), privacy: .public)
                """)
        }
    }

    private func findTextSubviews() -> (editor: (view: UIView, type: String)?, fragment: (view: UIView, type: String)?) {
        var editor: (view: UIView, type: String)?
        var fragment: (view: UIView, type: String)?
        var label: (view: UIView, type: String)?
        var queue: [(view: UIView, depth: Int)] = []
        queue.reserveCapacity(16)
        let maxViews = 64
        for child in subviews where !child.isHidden {
            if queue.count >= maxViews { break }
            queue.append((child, 1))
        }
        var index = 0
        while index < queue.count, editor == nil || fragment == nil {
            let (view, depth) = queue[index]
            index += 1
            // Not `String(describing:)`: it looks for protocols first, 1.2 ms of the main thread a search
            // (docs/perf-log.md, "Speed pass, part two"), and the field takes the focus in every launch.
            let name = NSStringFromClass(type(of: view))
            if editor == nil, name.contains("FieldEditor") {
                editor = (view, name)
            }
            if fragment == nil, name.contains("LayoutFragment") {
                fragment = (view, name)
            } else if fragment == nil, label == nil, name.contains("UITextFieldLabel") {
                label = (view, name)
            }
            if depth < 3, queue.count < maxViews {
                for child in view.subviews where !child.isHidden {
                    if queue.count >= maxViews { break }
                    queue.append((child, depth + 1))
                }
            }
        }
        return (editor, fragment ?? label)
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        if completion != nil { styleCompletion() }
    }

    /// Right after the text, in the field's font and ink on the selection's tint, cut at the field's
    /// end (never past it, never over the clear button).
    private func layoutCompletion() {
        styleCompletion()
        let area = editingRect(forBounds: bounds)
        let end = super.caretRect(for: endOfDocument)
        let lineHeight = (font ?? completionLabel.font).lineHeight
        let width = min(completionLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: lineHeight)).width,
                        max(0, area.maxX - end.minX))
        let frame = CGRect(x: end.minX, y: end.midY - lineHeight / 2, width: width, height: lineHeight)
        let host = completionLabel.superview ?? self
        completionLabel.frame = convert(frame, to: host)
        host.bringSubviewToFront(completionLabel)
    }

    private func styleCompletion() {
        completionLabel.font = font
        completionLabel.textColor = textColor
        // The system's selection: Plain's accent (the shell's tint), lightly. Not the inherited
        // tint: with the sheet up UIKit dims it to gray, and the completion read as inactive.
        let tint = Palette.accent
        completionLabel.backgroundColor = tint.withAlphaComponent(FixedChoices.inlineCompletionHighlightAlpha)
    }
}

/// The resting pill's "Address" button for VoiceOver while the Dark Pages indicator is an element
/// of its own: it reads everything from the pill, so it never goes stale.
private final class PillAccessibilityElement: UIAccessibilityElement {
    private weak var pill: AddressPill?

    init(pill: AddressPill) {
        self.pill = pill
        super.init(accessibilityContainer: pill)
    }

    override var accessibilityLabel: String? {
        get { pill?.accessibilityLabel }
        set {}
    }

    override var accessibilityValue: String? {
        get { pill?.accessibilityValue }
        set {}
    }

    override var accessibilityHint: String? {
        get { pill?.accessibilityHint }
        set {}
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get { pill?.accessibilityTraits ?? .button }
        set {}
    }

    override var accessibilityIdentifier: String? {
        get { AddressPill.identifier }
        set {}
    }

    /// The bar's gestures as actions (Previous and Next Tab, …), which the shell sets on the pill.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { pill?.accessibilityCustomActions }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        pill?.activateFromAccessibility()
        return pill != nil
    }
}
#endif
