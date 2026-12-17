#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Observation
import PerfSignposts
import UIKit
import WebEngine
import WebKit

// MARK: - Hide Distracting Items

/// One window's Hide Distracting Items: the session on the page, the loop that waits for its
/// taps, and the bar that stands in for the chrome meanwhile. One stored property on
/// `BrowserViewController`.
final class HiddenItemsUIState: Observable {
    private let observation = ObservationRegistrar()
    var session: HiddenItemsSession?
    /// The tab the session picks on: anything else on screen ends it.
    var tabID: UUID?
    var taps: Task<Void, Never>?
    /// The scene leaving the foreground ends picking as Done.
    var resignObserver: (any NSObjectProtocol)?
    /// Between the tap on the menu item and the page answering.
    var isStarting = false
    private var _isBarShown = false
    /// Whether the Hide Items bar is showing (observed without allocating the lazy bar view).
    var isBarShown: Bool {
        get {
            observation.access(self, keyPath: \.isBarShown)
            return _isBarShown
        }
        set {
            guard _isBarShown != newValue else { return }
            observation.withMutation(of: self, keyPath: \.isBarShown) { _isBarShown = newValue }
        }
    }
    lazy var bar = HideItemsBar()
    /// Tie to the root view's keyboard guide: active only while the bar shows (an active tie to it
    /// binds the root view's layout to keyboard animations).
    var keyboardTie: NSLayoutConstraint?
}

extension BrowserViewController {
    /// The page sheet's item: Hide Distracting Items, or, once the site has hidden items, a menu
    /// with Hide More Items and Show Hidden Items (state rules §4).
    func hiddenItemsMenuItems(for tab: Tab, rules: ControlRules) -> [UIMenuElement] {
        guard rules.hideItems else { return [] }
        let hide = UIAction(
            title: String(localized: "Hide Distracting Items"), image: UIImage(systemName: "eye.slash")
        ) { [weak self] _ in self?.beginHidingItems() }
        hide.accessibilityIdentifier = "menu.hideItems"
        guard rules.showHiddenItems else { return [hide] }
        let count = rules.state.hiddenItemCount
        let more = UIAction(title: String(localized: "Hide More Items"), image: UIImage(systemName: "eye.slash")) { [weak self] _ in
            self?.beginHidingItems()
        }
        more.accessibilityIdentifier = "menu.hideItems"
        let show = UIAction(
            title: String(localized: "Show Hidden Items"),
            subtitle: count == 1 ? String(localized: "1 item") : String(localized: "\(count) items"),
            image: UIImage(systemName: "eye")
        ) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            Signposts.signposter.emitEvent(Signposts.showHiddenItems)
            // The items come back in place (they fade in): a tick for the state that changed.
            Haptic.selection.play(in: view)
            session.pool.showHiddenItems(on: tab)
            updateButtons()
        }
        show.accessibilityIdentifier = "menu.showHiddenItems"
        let menu = UIMenu(
            title: String(localized: "Hidden Items"),
            subtitle: count == 1 ? String(localized: "1 item") : String(localized: "\(count) items"),
            image: UIImage(systemName: "eye.slash"), children: [more, show]
        )
        menu.accessibilityIdentifier = "menu.hiddenItems"
        return [menu]
    }

    var isHidingItems: Bool { hiddenItemsUI.session != nil || hiddenItemsUI.isStarting }
    var isShowingHideItemsBar: Bool { hiddenItemsUI.isBarShown }

    /// Starts picking on the page on screen: the bar stands aside (as for Find) and the pick bar
    /// takes its place; a tap on the page hides the item under it.
    func beginHidingItems() {
        guard !isHidingItems, let tab = currentTab, currentRules().hideItems else { return }
        Signposts.signposter.emitEvent(Signposts.hideItems, "begin")
        hiddenItemsUI.isStarting = true
        hiddenItemsUI.tabID = tab.id
        showHideItemsBar()
        Task { [weak self] in
            guard let self else { return }
            let reduce = Motion.prefersCrossfade
            let look = HiddenItemsLook(
                accent: Palette.accent, dissolve: reduce ? Motion.crossfadeDuration : Motion.hideItemDissolve,
                scale: Motion.hideItemDissolveScale, blur: Motion.hideItemDissolveBlur, reduceMotion: reduce
            )
            session.pool.hiddenItemsReturnFade = Motion.crossfadeDuration
            let started = await session.pool.beginHidingItems(on: tab, look: look)
            hiddenItemsUI.isStarting = false
            guard let started, hiddenItemsUI.tabID == tab.id, currentTab === tab else {
                if let started { await session.pool.endHidingItems(started, keep: false) }
                // The page couldn't be picked on (it went away, or its script didn't answer).
                if hiddenItemsUI.tabID == tab.id { leaveHidingItems() }
                Haptic.nothingThere.play(in: view)
                return
            }
            hiddenItemsUI.session = started
            // Leaving the app (the switcher, a call, the lock) ends picking as Done: what went stays.
            hiddenItemsUI.resignObserver = NotificationCenter.default.addObserver(
                forName: UIScene.willDeactivateNotification, object: view.window?.windowScene, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.endHidingItems(keep: true) }
            }
            hiddenItemsUI.taps = Task { [weak self] in await self?.takeTaps(started) }
        }
    }

    /// Each tap on the page, until the session ends: a hidden item goes with a soft haptic (it
    /// went away) and the bar counts it; a tap on something Plain won't hide is refused.
    private func takeTaps(_ picking: HiddenItemsSession) async {
        while let pick = await session.pool.nextHiddenItem(in: picking) {
            guard hiddenItemsUI.session === picking else { return }
            switch pick {
            case .hidden:
                Signposts.signposter.emitEvent(Signposts.hideItems, "hide")
                Haptic.close.play(in: view)
                hiddenItemsUI.bar.setCount(picking.hiddenCount)
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Hidden"))
                if let page = currentTab.flatMap({ session.pool.webView(for: $0) }) {
                    UIAccessibility.post(notification: .layoutChanged, argument: page)
                }
            case .refused:
                Signposts.signposter.emitEvent(Signposts.hideItems, "refuse")
                Haptic.nothingThere.play(in: view)
                // Said on the bar too: a haptic alone is missed (or off).
                hiddenItemsUI.bar.showRefusal()
            }
        }
    }

    /// Done (`keep`) or Cancel: the bar goes, the chrome comes back, and what was hidden is kept
    /// for the site or comes back.
    func endHidingItems(keep: Bool) {
        guard isHidingItems else { return }
        if keep {
            Signposts.signposter.emitEvent(Signposts.hideItems, "done")
        } else {
            Signposts.signposter.emitEvent(Signposts.hideItems, "cancel")
        }
        let picking = hiddenItemsUI.session
        leaveHidingItems()
        guard let picking else { return }
        Task { [weak self] in
            await self?.session.pool.endHidingItems(picking, keep: keep)
            self?.updateButtons()
        }
    }

    func leaveHidingItems(animated: Bool = true) {
        hiddenItemsUI.session = nil
        hiddenItemsUI.isStarting = false
        hiddenItemsUI.tabID = nil
        hiddenItemsUI.taps?.cancel()
        hiddenItemsUI.taps = nil
        if let observer = hiddenItemsUI.resignObserver { NotificationCenter.default.removeObserver(observer) }
        hiddenItemsUI.resignObserver = nil
        hiddenItemsUI.isBarShown = false
        hiddenItemsUI.bar.hide(animated: animated)
        if hiddenItemsUI.bar.isHidden {
            hiddenItemsUI.keyboardTie?.isActive = false
        }
        setChromeHiddenForFind(false)
        updateButtons()
    }

    /// Picking ends as Done when its page is no longer the one on screen: another tab, another
    /// page, the switcher, the reader, a sheet, the private lock. What was hidden already went in
    /// front of the user, so it stays. Called from `updateButtons`.
    func endHidingItemsIfLeft() {
        guard isHidingItems, let id = hiddenItemsUI.tabID else { return }
        let site = hiddenItemsUI.session?.site
        let stays = currentTab?.id == id
            && (site == nil || currentTab?.siteKey == site)
            && currentTab?.isLoading == false
            && !isShowingGallery && !isShowingReader && !isEditingAddress
            && privateLockUI.shield == nil
            && (presentedViewController == nil || presentedViewController?.isBeingDismissed == true)
        if !stays { endHidingItems(keep: true) }
    }

    func showHideItemsBar() {
        let bar = hiddenItemsUI.bar
        if bar.superview == nil {
            bar.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bar)
            // Rests at the safe area's bottom while hidden and untied so layout is never ambiguous.
            let rest = bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.s)
            rest.priority = .defaultLow
            // Active only while the bar shows: a tie to the root view's keyboard guide binds the
            // root view's layout to keyboard animations.
            hiddenItemsUI.keyboardTie = bar.bottomAnchor.constraint(
                equalTo: view.keyboardLayoutGuide.topAnchor, constant: -Spacing.s
            )
            NSLayoutConstraint.activate([
                bar.centerXAnchor.constraint(equalTo: chromeRow.centerXAnchor),
                bar.widthAnchor.constraint(equalTo: chromeRow.widthAnchor),
                rest,
                bar.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.rowHeight),
            ])
            bar.onCancel = { [weak self] in self?.endHidingItems(keep: false) }
            bar.onDone = { [weak self] in self?.endHidingItems(keep: true) }
            bar.didHide = { [weak self] in
                guard let self, !self.hiddenItemsUI.isBarShown else { return }
                self.hiddenItemsUI.keyboardTie?.isActive = false
            }
        }
        hiddenItemsUI.keyboardTie?.isActive = true
        view.bringSubviewToFront(bar)
        bar.setPrivate(currentTab?.isPrivate == true)
        bar.setCount(0)
        // The bar stands aside as it does for Find, and the pick bar takes its place.
        setChromeHiddenForFind(true)
        hiddenItemsUI.isBarShown = true
        bar.show()
        updateButtons()
    }
}

/// The pick bar: a glass capsule at the bottom of the window (where the find bar comes), Cancel,
/// what to do (then how many went), Done. It arrives as the toast does.
final class HideItemsBar: UIView {
    var onCancel: () -> Void = {}
    var onDone: () -> Void = {}
    /// Runs once a hide finishes without a newer show interrupting it (so the host releases the
    /// keyboard-guide tie only after the fade completes).
    var didHide: (() -> Void)?
    private let glass = Glass.makeView(shape: .capsule, interactive: true)
    private let label = UILabel()
    private let cancel = UIButton(type: .system)
    private let done = UIButton(type: .system)
    private(set) var isShowing = false
    /// Counts show/hide turns so an older hide animation's completion never fires for a newer one.
    private var hideToken = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textPrimary
        label.textAlignment = .center
        label.numberOfLines = 2
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.85
        label.accessibilityIdentifier = "hideItems.status"
        configure(cancel, title: String(localized: "Cancel"), color: Palette.textPrimary, weight: .regular)
        configure(done, title: String(localized: "Done"), color: Palette.accentOnGlass, weight: .semibold)
        cancel.accessibilityIdentifier = "hideItems.cancel"
        done.accessibilityIdentifier = "hideItems.done"
        cancel.addAction(UIAction { [weak self] _ in self?.onCancel() }, for: .primaryActionTriggered)
        done.addAction(UIAction { [weak self] _ in self?.onDone() }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [cancel, label, done])
        row.alignment = .center
        row.spacing = Spacing.xs
        row.translatesAutoresizingMaskIntoConstraints = false
        cancel.setContentHuggingPriority(.required, for: .horizontal)
        done.setContentHuggingPriority(.required, for: .horizontal)
        cancel.setContentCompressionResistancePriority(.required, for: .horizontal)
        done.setContentCompressionResistancePriority(.required, for: .horizontal)
        glass.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: Spacing.xs),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -Spacing.xs),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: Spacing.xs),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -Spacing.xs),
            cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            done.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        accessibilityIdentifier = "hideItems.bar"
        // VoiceOver's escape (a two-finger scrub) is Done, as a sheet's is its close.
        accessibilityViewIsModal = false
        alpha = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformEscape() -> Bool {
        onDone()
        return true
    }

    private func configure(_ button: UIButton, title: String, color: UIColor, weight: UIFont.Weight) {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.baseForegroundColor = color
        configuration.contentInsets = .init(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            let base = UIFont.preferredFont(forTextStyle: .subheadline)
            attributes.font = UIFont(descriptor: base.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: weight],
            ]), size: base.pointSize)
            return attributes
        }
        button.configuration = configuration
        Pointer.highlight(button, .capsule)
    }

    private var count = 0
    private var note: Task<Void, Never>?

    /// A refused tap: the bar says so for a moment, then what it said before.
    func showRefusal() {
        note?.cancel()
        let text = String(localized: "This item can’t be hidden")
        label.text = text
        UIAccessibility.post(notification: .announcement, argument: text)
        note = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.hiddenItemRefusalNote)
            guard !Task.isCancelled, let self else { return }
            label.text = nil
            setCount(count)
        }
    }

    /// What the bar says: what to do, then how many items went.
    func setCount(_ count: Int) {
        self.count = count
        // A new count replaces a refusal's note.
        note?.cancel()
        note = nil
        let text = switch count {
        case 0: String(localized: "Tap Items to Hide")
        case 1: String(localized: "1 Item Hidden")
        default: String(localized: "\(count) Items Hidden")
        }
        guard label.text != text else { return }
        label.text = text
    }

    /// The glass tint: Paper, or the private tint over a private tab (as the toast's).
    func setPrivate(_ isPrivate: Bool) {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        effect.isInteractive = true
        glass.effect = effect
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
    }

    /// Arrives as the arriving bar of a hand-over does (`galleryChromeArrive`: after the sheet
    /// has mostly cleared, so the two never cross), rising 12 pt as the toast does (a crossfade
    /// under Reduce Motion).
    func show() {
        guard !isShowing else { return }
        hideToken &+= 1
        isShowing = true
        isHidden = false
        if !Motion.prefersCrossfade { transform = CGAffineTransform(translationX: 0, y: 12) }
        Motion.animate(Motion.galleryChromeArrive) {
            self.alpha = 1
            self.transform = .identity
        }
        UIAccessibility.post(notification: .screenChanged, argument: label)
    }

    /// Leaves as the toast does: a quick fade, 8 pt down.
    func hide(animated: Bool = true) {
        guard isShowing || (!animated && !isHidden) else { return }
        isShowing = false
        hideToken &+= 1
        let token = hideToken
        let finish = { [weak self] in
            guard let self, !isShowing, self.hideToken == token else { return }
            isHidden = true
            didHide?()
        }
        guard animated else {
            alpha = 0
            return finish()
        }
        Motion.animate(Motion.quick, changes: {
            self.alpha = 0
            if !Motion.prefersCrossfade { self.transform = CGAffineTransform(translationX: 0, y: 8) }
        }, completion: Motion.ensured(Motion.quickSpring, finish))
    }
}

// MARK: - Full Page screenshots

/// The screenshot editor's Full Page for one window (`UIScreenshotService`), as Safari offers it:
/// the page on screen (the focused pane in a split), or the reader's article, as one PDF, opened
/// where the user was. Nothing for the start screen, a page still loading or failed, the
/// switcher, a sheet over the page, or the private lock (`ControlRules.fullPage`).
final class FullPageScreenshots: NSObject, UIScreenshotServiceDelegate {
    weak var browser: BrowserViewController?

    init(browser: BrowserViewController) {
        self.browser = browser
    }

    func screenshotService(
        _ screenshotService: UIScreenshotService,
        generatePDFRepresentationWithCompletion completionHandler: @escaping (Data?, Int, CGRect) -> Void
    ) {
        generate(completionHandler)
    }

    /// The answer: once, always (nil when there is no page to give).
    func generate(_ completionHandler: @escaping (Data?, Int, CGRect) -> Void) {
        var answered = false
        let answer: (Data?, Int, CGRect) -> Void = { data, page, rect in
            guard !answered else { return }
            answered = true
            completionHandler(data, page, rect)
        }
        let state = Signposts.signposter.beginInterval(Signposts.fullPage)
        guard let browser, let source = browser.fullPageSource() else {
            Signposts.signposter.endInterval(Signposts.fullPage, state, "none")
            return answer(nil, 0, .zero)
        }
        // What is on screen now, read before anything can move.
        let viewport = FullPagePDF.viewport(of: source.webView)
        Task { @MainActor [weak browser] in
            let made = await FullPagePDF.make(from: source.webView, viewport: viewport)
            // A private page whose lock came up meanwhile gives nothing.
            guard let made, let browser, !(source.isPrivate && browser.privateLockUI.shield != nil) else {
                Signposts.signposter.endInterval(Signposts.fullPage, state, "none")
                return answer(nil, 0, .zero)
            }
            Signposts.signposter.endInterval(Signposts.fullPage, state, "pdf")
            answer(made.data, made.location.page, made.location.rect)
        }
    }
}

#if DEBUG
/// UI tests only (`-PlainFullPageProbe`): the screenshot editor can't be driven from a test, so a
/// Darwin notification from the test asks for the same answer, and a tiny element reports it
/// ("pdf <pages> <page>" or "none").
final class FullPageProbe {
    static let argument = "-PlainFullPageProbe"
    static let notification = "dev.plain.fullPageProbe"
    let report = UILabel()
    weak var screenshots: FullPageScreenshots?

    init(in view: UIView, screenshots: FullPageScreenshots) {
        self.screenshots = screenshots
        report.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        report.alpha = 0.02
        report.isAccessibilityElement = true
        report.accessibilityIdentifier = "fullPageProbe"
        report.accessibilityLabel = "idle"
        view.addSubview(report)
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), observer, { _, observer, _, _, _ in
                guard let observer else { return }
                nonisolated(unsafe) let pointer = observer
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { Unmanaged<FullPageProbe>.fromOpaque(pointer).takeUnretainedValue().ask() }
                }
            }, Self.notification as CFString, nil, .deliverImmediately
        )
    }

    func ask() {
        report.accessibilityLabel = "asking"
        screenshots?.generate { [weak self] data, page, _ in
            let pages = data.flatMap { CGPDFDocument(CGDataProvider(data: $0 as CFData)!)?.numberOfPages } ?? 0
            self?.report.accessibilityLabel = data == nil ? "none" : "pdf \(pages) \(page)"
        }
    }
}
#endif

extension BrowserViewController {
    /// Gives this window's scene its Full Page answer (each window its own).
    func claimScreenshotService() {
        guard let scene = view.window?.windowScene, let service = scene.screenshotService else { return }
        if fullPageScreenshots == nil {
            let screenshots = FullPageScreenshots(browser: self)
            fullPageScreenshots = screenshots
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(FullPageProbe.argument) {
                fullPageProbe = FullPageProbe(in: view, screenshots: screenshots)
            }
            #endif
        }
        if service.delegate !== fullPageScreenshots { service.delegate = fullPageScreenshots }
    }

    /// The web view Full Page draws, when the rules allow one now: the reader's over the page, or
    /// the focused pane's page.
    func fullPageSource() -> (webView: WKWebView, isPrivate: Bool)? {
        guard currentRules().fullPage, !isShowingGallery, privateLockUI.shield == nil, presentedViewController == nil,
              let tab = currentTab else { return nil }
        if let reader = engineUI.reader.webView { return (reader, tab.isPrivate) }
        guard let page = session.pool.webView(for: tab), page.window != nil else { return nil }
        return (page, tab.isPrivate)
    }
}
#endif
