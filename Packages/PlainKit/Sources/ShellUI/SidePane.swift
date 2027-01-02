#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import Reader
import UIKit
import WebEngine
import WebKit

enum SidePaneSection: String, CaseIterable {
    case reader, find, history, messages

    /// The sections the pane offers. Messages is there from the first frame wherever the app has it (`MessagesEntry.isOffered`): a pane
    /// open at a cold launch is built before the service exists.
    static var shown: [SidePaneSection] {
        shown(messages: MessagesEntry.isOffered || MessagesEntry.model != nil)
    }

    static func shown(messages: Bool) -> [SidePaneSection] {
        messages ? allCases : [.reader, .find, .history]
    }

    var title: String {
        switch self {
        case .reader: String(localized: "Reader")
        case .find: String(localized: "Find")
        case .history: String(localized: "History")
        case .messages: String(localized: "Messages")
        }
    }

    var symbol: String {
        switch self {
        case .reader: "doc.plaintext"
        case .find: "text.magnifyingglass"
        case .history: "clock"
        case .messages: Glyph.messages.rawValue
        }
    }
}

/// The side pane: a column beside the page on a wide screen. It acts on the focused page. Its column comes from
/// `DuoLayout.sidePaneColumn`; the browser places and slides it (`+SidePane`). Each section is built the first time it shows.
final class SidePaneController: UIViewController {
    weak var browser: BrowserViewController?
    private(set) var section: SidePaneSection = .reader
    /// `SidePaneSection.shown`; a test gives its own.
    private let offered: @MainActor () -> [SidePaneSection]
    private(set) lazy var picker = SidePanePicker(sections: offered())
    private let closeButton = UIButton(type: .system)
    /// Full Width / Show Page: a gesture is never the only way (docs/ui-reference.md).
    private let expandButton = UIButton(type: .system)
    private let header = UIView()
    private let content = UIView()
    private let separator = UIView()
    private let statusGround = UIView()
    private lazy var statusGroundHeight = statusGround.heightAnchor.constraint(equalToConstant: 0)
    private var sections: [SidePaneSection: UIViewController & SidePaneContent] = [:]
    private var headerTop: NSLayoutConstraint!
    private(set) var headerArrangement = SidePaneHeaderPlacement.Arrangement.barRow
    /// `SidePaneMetrics.headerTrailing`, or clear of the status items where the header shares their row.
    private var headerTrailingInset = SidePaneMetrics.headerTrailing
    private var movingWidth: CGFloat?
    /// Swapped for a fixed width while the divider moves (`freezeContent`), so the sections lay out once per settle, not per frame.
    private var contentTrailing: NSLayoutConstraint!
    private var contentWidth: NSLayoutConstraint!
    /// Swapped for its width while the divider moves.
    private var headerTrailing: NSLayoutConstraint!
    private var headerWidth: NSLayoutConstraint!
    /// Under the header at rest; held where it is while the divider moves, so the content's height never changes then.
    private var contentUnderHeader: NSLayoutConstraint!
    private var contentTop: NSLayoutConstraint!
    private var expandShown: NSLayoutConstraint!
    /// The expand button reads Show Page (a selected system button draws a plate).
    private var showsTakeOver = false
    private var expandHidden: NSLayoutConstraint!
    /// In from the column's edge by the fold's width where the pane's paper runs across the fold to the page (`setLeadingInset`).
    private var headerLeading: NSLayoutConstraint!
    private var contentLeading: NSLayoutConstraint!
    private var leadingInset: CGFloat = 0

    init(sections offered: @escaping @MainActor () -> [SidePaneSection] = { SidePaneSection.shown }) {
        self.offered = offered
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.accessibilityIdentifier = "sidePane"
        view.clipsToBounds = true
        picker.onSelect = { [weak self] index in
            guard let self, picker.sections.indices.contains(index) else { return }
            browser?.showSidePaneSection(picker.sections[index], cause: .user)
        }
        picker.setUnread(MessagesUnreadWatch.unread)
        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(weight: .semibold)), for: .normal)
        closeButton.tintColor = .secondaryLabel
        // At the largest text sizes the symbols stop growing, so they never crowd the picker.
        closeButton.maximumContentSizeCategory = .extraExtraExtraLarge
        expandButton.maximumContentSizeCategory = .extraExtraExtraLarge
        closeButton.accessibilityLabel = String(localized: "Hide Side Pane")
        LargeContent.show(closeButton, title: String(localized: "Hide Side Pane"), image: UIImage(systemName: "xmark"))
        LargeContent.show(expandButton, title: nil, image: nil)
        closeButton.accessibilityIdentifier = "sidePane.close"
        Pointer.highlight(closeButton, .circle)
        closeButton.addAction(UIAction { [weak self] _ in self?.browser?.closeSidePane(animated: true, cause: .user) }, for: .primaryActionTriggered)
        separator.backgroundColor = .separator
        expandButton.tintColor = .secondaryLabel
        expandButton.accessibilityIdentifier = "sidePane.expand"
        expandButton.addAction(UIAction { [weak self] _ in self?.browser?.toggleSidePaneTakeOver(cause: .user) }, for: .primaryActionTriggered)
        expandButton.isHidden = true
        setExpandLook(takesOver: false)

        statusGround.backgroundColor = Palette.privateBandGlassTint
        statusGround.isUserInteractionEnabled = false
        statusGround.alpha = 0
        for subview in [header, content, separator, statusGround] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        // Over the content: while the divider moves the header may step down over it.
        Paper.apply(to: header)
        view.bringSubviewToFront(header)
        for subview in [picker, expandButton, closeButton] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(subview)
        }
        headerTop = header.topAnchor.constraint(equalTo: view.topAnchor)
        let pixel = 1 / max(traitCollection.displayScale, 1)
        headerLeading = header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: SidePaneMetrics.margin)
        contentLeading = content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: pixel)
        NSLayoutConstraint.activate([
            statusGround.topAnchor.constraint(equalTo: view.topAnchor),
            statusGround.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusGround.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusGroundHeight,
            separator.topAnchor.constraint(equalTo: view.topAnchor),
            separator.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.widthAnchor.constraint(equalToConstant: pixel),

            headerTop,
            headerLeading,
            // A divider dragged past the pane's minimum clips the header instead of breaking its constraints.
            header.widthAnchor.constraint(greaterThanOrEqualToConstant: SidePaneMetrics.minimumHeaderWidth),
            header.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            picker.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            picker.topAnchor.constraint(equalTo: header.topAnchor),
            picker.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            // The two 44 pt targets overlap by `buttonOverlap`, so the picker gets the room.
            expandButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: SidePaneMetrics.buttonOverlap),
            expandButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            expandButton.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            expandButton.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            closeButton.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),

            contentLeading,
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        contentTrailing = content.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        contentTrailing.isActive = true
        contentUnderHeader = content.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Spacing.s)
        contentUnderHeader.isActive = true
        contentTop = content.topAnchor.constraint(equalTo: view.topAnchor)
        contentWidth = content.widthAnchor.constraint(equalToConstant: 0)
        headerTrailing = header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -SidePaneMetrics.headerTrailing)
            .withPriority(.required - 1)
        headerTrailing.isActive = true
        headerWidth = header.widthAnchor.constraint(equalToConstant: 0)
        expandShown = picker.trailingAnchor.constraint(equalTo: expandButton.leadingAnchor, constant: SidePaneMetrics.pickerIntoButton)
        expandHidden = picker.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: SidePaneMetrics.pickerIntoButton)
        expandHidden.isActive = true
    }

    /// The divider is moving: the content keeps its width until `unfreezeContent`, so no section lays out per frame.
    func freezeContent() {
        loadViewIfNeeded()
        guard !contentWidth.isActive else { return }
        contentWidth.constant = content.bounds.width
        contentTop.constant = content.frame.minY
        headerWidth.constant = header.bounds.width
        contentTrailing.isActive = false
        contentUnderHeader.isActive = false
        headerTrailing.isActive = false
        contentWidth.isActive = true
        contentTop.isActive = true
        headerWidth.isActive = true
    }

    /// A settle that widens the pane: one layout pass, at the start, and the column uncovers it as it moves.
    func setFrozenContentWidth(_ width: CGFloat) {
        guard isViewLoaded, contentWidth.isActive, contentWidth.constant != width else { return }
        contentWidth.constant = width
    }

    /// While the divider moves the header takes the `width` in view, so its buttons stay at the pane's trailing edge. Only its three
    /// controls lay out per frame.
    func setVisibleWidthWhileMoving(_ width: CGFloat) {
        guard isViewLoaded, headerWidth.isActive else { return }
        movingWidth = width
        let header = max(SidePaneMetrics.minimumHeaderWidth, width - headerLeading.constant - headerTrailingInset)
        if headerWidth.constant != header { headerWidth.constant = header }
    }

    /// Partly folded, the pane's paper runs from the page's edge across the fold, and the header and the content keep to their side.
    func setLeadingInset(_ inset: CGFloat) {
        loadViewIfNeeded()
        guard leadingInset != inset else { return }
        headerLeading.constant += inset - leadingInset
        contentLeading.constant += inset - leadingInset
        leadingInset = inset
    }

    func unfreezeContent() {
        guard isViewLoaded, contentWidth.isActive else { return }
        contentWidth.isActive = false
        contentTop.isActive = false
        headerWidth.isActive = false
        contentTrailing.isActive = true
        contentUnderHeader.isActive = true
        headerTrailing.isActive = true
        movingWidth = nil
    }

    /// Frozen or not.
    var contentWidthNow: CGFloat { content.bounds.width }

    /// `available`: the divider can move (not partly folded).
    func setTakeOver(available: Bool, active: Bool) {
        loadViewIfNeeded()
        if expandButton.isHidden == available {
            expandButton.isHidden = !available
            expandHidden.isActive = !available
            expandShown.isActive = available
        }
        if showsTakeOver != active { setExpandLook(takesOver: active) }
    }

    private func setExpandLook(takesOver: Bool) {
        showsTakeOver = takesOver
        let symbol = takesOver ? "rectangle.split.2x1" : "arrow.up.left.and.arrow.down.right"
        let image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
        expandButton.setImage(image, for: .normal)
        expandButton.accessibilityLabel = takesOver ? String(localized: "Show Page") : String(localized: "Full Width")
        LargeContent.set(expandButton, title: expandButton.accessibilityLabel, image: UIImage(systemName: symbol))
    }

    /// What the header needs beside the status items to share their row (`SidePaneHeaderPlacement.make`). Both buttons count even while
    /// expand is hidden, so the arrangement never hangs on the order the two are set.
    var headerRoom: CGFloat {
        loadViewIfNeeded()
        let buttons = 2 * Metrics.tapTarget - SidePaneMetrics.buttonOverlap
        return SidePaneMetrics.margin
            + max(SidePaneMetrics.minimumHeaderWidth, picker.glyphsWidth - SidePaneMetrics.pickerIntoButton + buttons)
    }

    /// `animated` (the divider moving): a change of row glides instead of stepping in one frame.
    func setHeaderPlacement(_ placement: SidePaneHeaderPlacement, animated: Bool = false) {
        loadViewIfNeeded()
        let changed = placement.arrangement != headerArrangement
        headerArrangement = placement.arrangement
        let trailingInset = placement.arrangement == .statusLine
            ? max(SidePaneMetrics.headerTrailing, placement.trailingClearance)
            : SidePaneMetrics.headerTrailing
        if headerTop.constant != placement.top { headerTop.constant = placement.top }
        if headerTrailingInset != trailingInset {
            headerTrailingInset = trailingInset
            headerTrailing.constant = -trailingInset
            // The header's width is its own while the divider moves, so the new inset must be laid out now.
            if let movingWidth { setVisibleWidthWhileMoving(movingWidth) }
        }
        guard changed, animated, view.window != nil, !Motion.prefersCrossfade else { return }
        UIView.animate(Motion.quick) { self.view.layoutIfNeeded() }
    }

    func setSeparatorHidden(_ hidden: Bool) {
        loadViewIfNeeded()
        if separator.isHidden != hidden { separator.isHidden = hidden }
    }

    /// The top band's Coal runs on over the pane, as high as the status bar.
    func setStatusGround(height: CGFloat, shown: Bool) {
        loadViewIfNeeded()
        if statusGroundHeight.constant != height { statusGroundHeight.constant = height }
        let alpha: CGFloat = shown ? 1 : 0
        if statusGround.alpha != alpha { statusGround.alpha = alpha }
    }

    func setMessagesUnread(_ unread: MessagesUnread) {
        guard isViewLoaded else { return }
        picker.setUnread(unread)
    }

    /// Messages' service arrived (after the first frame): the picker gains its segment, and a Messages section built before it gets its
    /// content. Cheap when nothing changed.
    func messagesDidArrive() {
        guard isViewLoaded else { return }
        let shown = offered()
        if shown != picker.sections {
            let onScreen = view.window != nil && !view.isHidden
            picker.setSections(shown, selected: shown.firstIndex(of: section) ?? 0, animated: onScreen)
        }
        (sections[.messages] as? SidePaneMessages)?.attachIfNeeded()
    }

    /// The section the window asked for. What shows is `section`: the same, except Reader where it cannot work for the page, which shows
    /// a stand-in and dims its segment. The ask is kept, so the page's article arriving brings Reader back.
    private(set) var asked: SidePaneSection = .reader

    /// Builds the section the first time.
    func show(_ section: SidePaneSection) {
        asked = section
        showWhatWorks()
    }

    private func showWhatWorks() {
        loadViewIfNeeded()
        let unusable = browser?.sidePaneReaderUnusable ?? false
        picker.setUsable(!unusable, for: .reader)
        let target = asked == .reader && unusable ? (browser?.sidePaneReaderStandIn ?? .history) : asked
        guard target != section || sections[target] == nil || sections[target]?.view.isHidden != false else { return }
        display(target)
    }

    private func display(_ section: SidePaneSection) {
        let animated = view.window != nil && !view.isHidden && section != self.section
        picker.select(picker.sections.firstIndex(of: section) ?? 0, animated: animated)
        let previous = sections[self.section]
        self.section = section
        let controller = sections[section] ?? makeSection(section)
        sections[section] = controller
        if controller.parent == nil {
            addChild(controller)
            controller.view.frame = content.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            content.addSubview(controller.view)
            controller.didMove(toParent: self)
        }
        let swap = {
            if previous !== controller { previous?.view.isHidden = true }
            controller.view.isHidden = false
        }
        if animated, previous !== controller {
            Motion.crossfade(content, changes: swap)
        } else {
            swap()
        }
        controller.sectionDidShow()
    }

    func pageDidChange() {
        // What a section holds never outlives its page's mode, on screen or not.
        (sections[.reader] as? SidePaneReader)?.dropArticleOfOtherMode()
        (sections[.find] as? SidePaneFind)?.dropPrivateQuery()
        guard isViewLoaded, view.window != nil else { return }
        let before = section
        showWhatWorks()
        // A section just shown has read the page already (`sectionDidShow`).
        if section == before { sections[section]?.pageDidChange() }
    }

    /// The pane is leaving the screen. Folded under the switcher, the article and the matches wait: the window may unfold again before
    /// the switcher leaves, which decides (`removeGallery`).
    func paneWillHide(underSwitcher: Bool = false) {
        for (section, controller) in sections where !underSwitcher || section == .messages { controller.paneWillHide() }
    }

    #if DEBUG
    /// `-PlainPaneWalk <seconds>`, Debug builds: the picker walks its sections as taps would, for a screen recording.
    func debugWalkPicker() async {
        for section in [SidePaneSection.reader, .history, .messages, .find] {
            picker.debugTap(section)
            try? await Task.sleep(for: .seconds(1.2))
        }
        picker.debugTap(.history)
        try? await Task.sleep(for: .seconds(0.1))
        picker.debugTap(.reader)
    }

    func debugFind(_ query: String) {
        (sections[.find] as? SidePaneFind)?.debugSearch(query)
    }
    #endif

    var findHasMatches: Bool {
        section == .find && (sections[.find] as? SidePaneFind)?.hasMatches == true
    }

    func findStep(by delta: Int) {
        guard section == .find else { return }
        _ = (sections[.find] as? SidePaneFind)?.step(by: delta)
    }

    func focusSection() {
        sections[section]?.focus()
    }

    private func makeSection(_ section: SidePaneSection) -> UIViewController & SidePaneContent {
        switch section {
        case .reader: SidePaneReader(browser: browser)
        case .find: SidePaneFind(browser: browser)
        case .history: SidePaneHistory(browser: browser)
        case .messages: SidePaneMessages(browser: browser)
        }
    }

    /// Builds the hidden Messages section without showing the side pane, so a deferred conversation open whose pane step is dropped can
    /// open its conversation there directly.
    func prepareMessages() -> MessagesViewController? {
        loadViewIfNeeded()
        let controller = sections[.messages] ?? makeSection(.messages)
        sections[.messages] = controller
        if controller.parent == nil {
            addChild(controller)
            controller.view.frame = content.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            controller.view.isHidden = section != .messages
            content.addSubview(controller.view)
            controller.didMove(toParent: self)
        }
        (controller as? SidePaneMessages)?.attachIfNeeded()
        return messages
    }

    var messages: MessagesViewController? {
        (sections[.messages] as? SidePaneMessages)?.messages
    }
}

enum SidePaneMetrics {
    static let margin = CGFloat(FixedChoices.sidePaneMargin)
    static let headerTrailing = CGFloat(FixedChoices.sidePaneHeaderTrailing)
    static let buttonOverlap = CGFloat(FixedChoices.sidePaneHeaderButtonOverlap)
    static let pickerIntoButton = CGFloat(FixedChoices.sidePanePickerOverlap)
    /// The header at the pane's minimum width.
    static let minimumHeaderWidth = CGFloat(FixedChoices.sidePaneMinimumWidth) - margin - headerTrailing
    static let fieldHeight = CGFloat(FixedChoices.sidePaneFieldHeight)
    static let fieldPadding = CGFloat(FixedChoices.sidePaneFieldPadding)
    static let fieldSymbolGap = CGFloat(FixedChoices.sidePaneFieldSymbolGap)
}

@MainActor
protocol SidePaneContent: AnyObject {
    func sectionDidShow()
    func pageDidChange()
    func paneWillHide()
    func focus()
}

extension SidePaneContent {
    func paneWillHide() {}
    func focus() {}
}

// MARK: - Reader

/// The focused page's article beside it, in its own reader web view from the pool. A tapped link opens in the page.
final class SidePaneReader: UIViewController, SidePaneContent, UIScrollViewDelegate {
    private weak var browser: BrowserViewController?
    let presenter = ReaderPresenter()
    private let message = UILabel()
    private var task: Task<Void, Never>?
    /// The page the article on screen came from.
    private var shownPage: (webView: WKWebView, url: URL?)?
    var articleIsPrivate = false

    init(browser: BrowserViewController?) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        message.font = .preferredFont(forTextStyle: .body)
        message.adjustsFontForContentSizeCategory = true
        message.textColor = .secondaryLabel
        message.numberOfLines = 0
        message.textAlignment = .center
        message.accessibilityIdentifier = "sidePane.reader.message"
        message.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(message)
        NSLayoutConstraint.activate([
            message.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -Spacing.xl),
            message.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.l),
            message.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Spacing.l),
        ])
        presenter.onOpenLink = { [weak self] url in self?.browser?.openFromSidePane(url, cause: .user) }
        presenter.onShown = { [weak self] in self?.message.isHidden = true }
    }

    func sectionDidShow() { refresh() }
    func pageDidChange() { refresh() }

    /// A page still loading keeps what shows until it has said whether it has an article.
    private func refresh() {
        guard let browser else { return }
        guard let tab = browser.currentTab, tab.url != nil,
              let page = browser.session.pool.webView(for: tab) else {
            return showMessage(String(localized: "Open a page to read it here."))
        }
        dropArticleOfOtherMode()
        if let shownPage, shownPage.webView === page, shownPage.url == page.url, presenter.isShowing { return }
        switch browser.session.reader.isAvailable(in: page) {
        case nil:
            // The check reports when the page has loaded (`onAvailability`).
            if !presenter.isShowing { showWaiting() }
        case false?:
            showMessage(String(localized: "This page has no article to read."))
        case true?:
            load(from: page, isPrivate: tab.isPrivate, profile: tab.profileID)
        }
    }

    private func load(from page: WKWebView, isPrivate: Bool, profile: ProfileID) {
        guard let browser else { return }
        task?.cancel()
        let url = page.url
        articleIsPrivate = isPrivate
        if !presenter.isShowing { showWaiting() }
        task = Task { [weak self, session = browser.session] in
            let article = try? await session.reader.article(in: page)
            guard let self, !Task.isCancelled else { return }
            guard let article else { return showMessage(String(localized: "This page has no article to read.")) }
            presenter.close(animated: false)
            presenter.prepare(pool: session.pool, pageURL: article.url, isPrivate: isPrivate, profile: profile, in: view, scrollDelegate: self)
            presenter.webView?.accessibilityIdentifier = "sidePane.readerView"
            shownPage = (page, url)
            try? await presenter.show(article)
        }
    }

    private func showWaiting() {
        message.text = String(localized: "Looking for an article…")
        message.isHidden = false
    }

    /// Also while another section shows.
    func dropArticleOfOtherMode() {
        if let tab = browser?.currentTab, tab.isPrivate != articleIsPrivate { clearArticle() }
    }

    private func clearArticle() {
        task?.cancel()
        presenter.close(animated: false)
        shownPage = nil
    }

    private func showMessage(_ text: String) {
        clearArticle()
        message.text = text
        message.isHidden = false
    }

    func paneWillHide() { clearArticle() }
}

// MARK: - Find

/// Find on Page as a list; a tap scrolls the page to the match and marks it. It searches as you type (`FixedChoices.findDebounce`),
/// and again when the page changes.
final class SidePaneFind: UIViewController, SidePaneContent, UITableViewDataSource, UITableViewDelegate,
    UITextFieldDelegate {
    private weak var browser: BrowserViewController?
    /// As History's field in the pane; the system's search field differs from it in height, shape and fill.
    private let fieldCapsule = UIView()
    private let field = UITextField()
    private let count = UILabel()
    private let table = UITableView(frame: .zero, style: .plain)
    private var result = PageFindResult.none
    private var task: Task<Void, Never>?
    private weak var searchedPage: WKWebView?
    private var current: Int?
    /// The query the shown results are for.
    private var shownQuery: String?
    /// The query was typed, or last searched, on a private page.
    private var queryIsPrivate = false
    init(browser: BrowserViewController?) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        field.placeholder = String(localized: "Find on Page")
        field.accessibilityIdentifier = "sidePane.findField"
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.delegate = self
        field.addAction(UIAction { [weak self] _ in self?.queryChanged() }, for: .editingChanged)
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.clearButtonMode = .whileEditing
        field.accessibilityTraits.insert(.searchField)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        fieldCapsule.backgroundColor = Palette.paperCard
        fieldCapsule.cornerConfiguration = .capsule()
        fieldCapsule.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(capsuleTapped)))
        let glass = UIImageView(image: UIImage(systemName: "magnifyingglass"))
        glass.tintColor = .secondaryLabel
        glass.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        glass.adjustsImageSizeForAccessibilityContentSizeCategory = true
        glass.setContentHuggingPriority(.required, for: .horizontal)
        glass.setContentCompressionResistancePriority(.required, for: .horizontal)
        for subview in [glass, field] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            fieldCapsule.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            fieldCapsule.heightAnchor.constraint(greaterThanOrEqualToConstant: SidePaneMetrics.fieldHeight),
            glass.leadingAnchor.constraint(equalTo: fieldCapsule.leadingAnchor, constant: SidePaneMetrics.fieldPadding),
            glass.centerYAnchor.constraint(equalTo: fieldCapsule.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: SidePaneMetrics.fieldSymbolGap),
            field.trailingAnchor.constraint(equalTo: fieldCapsule.trailingAnchor, constant: -SidePaneMetrics.fieldPadding),
            field.topAnchor.constraint(equalTo: fieldCapsule.topAnchor),
            field.bottomAnchor.constraint(equalTo: fieldCapsule.bottomAnchor),
        ])
        count.font = .preferredFont(forTextStyle: .footnote)
        count.adjustsFontForContentSizeCategory = true
        count.textColor = .secondaryLabel
        count.accessibilityIdentifier = "sidePane.findCount"
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.keyboardDismissMode = .onDrag
        table.register(UITableViewCell.self, forCellReuseIdentifier: "match")
        table.accessibilityIdentifier = "sidePane.findResults"
        for subview in [fieldCapsule, count, table] as [UIView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            fieldCapsule.topAnchor.constraint(equalTo: view.topAnchor),
            fieldCapsule.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: SidePaneMetrics.margin),
            fieldCapsule.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -SidePaneMetrics.margin),
            count.topAnchor.constraint(equalTo: fieldCapsule.bottomAnchor, constant: Spacing.s),
            count.leadingAnchor.constraint(equalTo: fieldCapsule.leadingAnchor, constant: Spacing.xs),
            count.trailingAnchor.constraint(equalTo: fieldCapsule.trailingAnchor),
            table.topAnchor.constraint(equalTo: count.bottomAnchor, constant: Spacing.xs),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        updateCount()
    }

    func sectionDidShow() {
        dropPrivateQuery()
        if searchedPage !== pageWebView { search() }
    }

    /// A regular page starts with none.
    func dropPrivateQuery() {
        guard queryIsPrivate, let tab = browser?.currentTab, !tab.isPrivate else { return }
        task?.cancel()
        queryIsPrivate = false
        field.text = nil
        if let searchedPage { PageFind.clear(in: searchedPage) }
        show(.none, for: nil)
    }

    func pageDidChange() {
        guard let page = pageWebView, page !== searchedPage || browser?.currentTab?.isLoading == false else { return }
        search()
    }

    func focus() {
        field.becomeFirstResponder()
    }

    @objc private func capsuleTapped() {
        field.becomeFirstResponder()
    }

    var query: String { field.text ?? "" }

    #if DEBUG
    func debugSearch(_ query: String) {
        field.text = query
        search()
    }

    var matchesForTests: (count: Int, page: WKWebView?) { (result.matches.count, searchedPage) }
    #endif

    func paneWillHide() {
        task?.cancel()
        if let searchedPage { PageFind.clear(in: searchedPage) }
        searchedPage = nil
        field.resignFirstResponder()
    }

    private var pageWebView: WKWebView? {
        guard let browser, let tab = browser.currentTab else { return nil }
        return browser.engineUI.reader.webView ?? browser.session.pool.webView(for: tab)
    }

    private func queryChanged() {
        task?.cancel()
        queryIsPrivate = browser?.currentTab?.isPrivate == true
        task = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.findDebounce)
            guard !Task.isCancelled else { return }
            self?.search()
        }
    }

    private func search() {
        task?.cancel()
        let query = field.text ?? ""
        queryIsPrivate = browser?.currentTab?.isPrivate == true
        guard let page = pageWebView else {
            show(.none, for: nil)
            return
        }
        if let searchedPage, searchedPage !== page { PageFind.clear(in: searchedPage) }
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            PageFind.clear(in: page)
            show(.none, for: page)
            return
        }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.sidePaneFind, id: signposter.makeSignpostID())
        task = Task { [weak self] in
            let found = await PageFind.find(query, in: page)
            signposter.endInterval(Signposts.sidePaneFind, interval, "\(found.total)")
            guard let self, !Task.isCancelled else { return }
            show(found, for: page)
        }
    }

    private func show(_ found: PageFindResult, for page: WKWebView?) {
        result = found
        shownQuery = field.text
        searchedPage = page
        current = nil
        table.reloadData()
        updateCount()
    }

    private func updateCount() {
        let query = field.text ?? ""
        if query.isEmpty {
            count.text = String(localized: "Type to find on this page.")
        } else if result.total == 0 {
            count.text = String(localized: "No matches")
        } else if result.hasMore {
            count.text = String(localized: "More than \(result.matches.count) matches, the first listed")
        } else {
            count.text = String(localized: "\(result.total) matches")
        }
    }

    /// Return goes to the next match, wrapping past the last; no matches bump (docs/ui-reference.md, "Haptics"). A search still on its
    /// way stays silent.
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        let query = field.text ?? ""
        let isCurrent = query == shownQuery
        guard !result.matches.isEmpty else {
            if isCurrent, !query.trimmingCharacters(in: .whitespaces).isEmpty { Haptic.nothingThere.play(in: field) }
            return false
        }
        let next = (current ?? -1) + 1
        reveal(next % result.matches.count)
        if isCurrent, next == result.matches.count { Haptic.selection.play(in: table) }
        return false
    }

    var hasMatches: Bool { !result.matches.isEmpty }

    /// 1 or -1, wrapping around. False with no matches.
    func step(by delta: Int) -> Bool {
        let count = result.matches.count
        guard count > 0 else { return false }
        let start = current ?? (delta > 0 ? -1 : 0)
        reveal(((start + delta) % count + count) % count)
        return true
    }

    private func reveal(_ index: Int) {
        guard let page = searchedPage else { return }
        browser?.givePageItsRoom(for: .pane, cause: .user)
        current = index
        table.selectRow(at: IndexPath(row: index, section: 0), animated: true, scrollPosition: .middle)
        Task { [weak self] in
            guard await PageFind.reveal(index, in: page) else {
                Haptic.nothingThere.play(in: self?.view)
                self?.search()
                return
            }
        }
    }

    // MARK: Table

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        result.matches.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "match", for: indexPath)
        let match = result.matches[indexPath.row]
        var content = UIListContentConfiguration.cell()
        let body = UIFont.preferredFont(forTextStyle: .subheadline)
        let text = NSMutableAttributedString(
            string: (match.before.isEmpty ? "" : "…" + match.before),
            attributes: [.font: body, .foregroundColor: UIColor.secondaryLabel]
        )
        let bold = UIFont.systemFont(ofSize: body.pointSize, weight: .semibold)
        text.append(NSAttributedString(string: match.match, attributes: [.font: bold, .foregroundColor: UIColor.label]))
        text.append(NSAttributedString(
            string: match.after + (match.after.isEmpty ? "" : "…"),
            attributes: [.font: body, .foregroundColor: UIColor.secondaryLabel]
        ))
        content.attributedText = text
        content.textProperties.numberOfLines = 3
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        cell.accessibilityIdentifier = "sidePane.match.\(indexPath.row)"
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        field.resignFirstResponder()
        reveal(indexPath.row)
    }
}

// MARK: - History

/// History beside the page: a row opens in the page, and the pane stays.
final class SidePaneHistory: UIViewController, SidePaneContent {
    private weak var browser: BrowserViewController?
    private var host: UIViewController?
    /// The profile whose history shows: the window's when it was built.
    private var shownProfile: ProfileID?

    init(browser: BrowserViewController?) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    func sectionDidShow() { buildIfNeeded() }

    func pageDidChange() { buildIfNeeded() }

    private func buildIfNeeded() {
        guard let browser else { return }
        let profile = browser.session.tabs.activeProfile
        guard host == nil || shownProfile != profile else { return }
        guard let history = browser.sheets.historyPane(onOpen: { [weak browser] url in browser?.openFromSidePane(url, cause: .user) }) else { return }
        if let host {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        addChild(history)
        history.view.frame = view.bounds
        history.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(history.view)
        history.didMove(toParent: self)
        host = history
        shownProfile = profile
    }
}
private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
#endif
