#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// What a cold launch opens to, decided by the app before the browser is built
/// (`LaunchRules.opening`): the screen, the hint the window left, and its picture decoding off the
/// main thread.
public struct LaunchPlan {
    public let opening: OpeningScreen
    public let hint: LaunchHint?
    public let picture: LaunchPicture?

    public init(opening: OpeningScreen, hint: LaunchHint? = nil, picture: LaunchPicture? = nil) {
        // No hint, no tab to show: search first.
        self.opening = hint == nil ? .search : opening
        self.hint = hint
        self.picture = picture
    }

    /// Search first, keyboard up, no tab behind it (first run, no tabs, a link from another app).
    public static let search = LaunchPlan(opening: .search)
}

/// The launch's state in the browser: the last tab standing in until its page is back, and the
/// frosted paper of a fresh search over a page.
final class LaunchUIState {
    var plan = LaunchPlan.search
    /// The last tab as it was, until the restored session gives the screen a real tab: the bar
    /// follows it so nothing in the chrome moves when the page arrives.
    var placeholder: LaunchHint?
    /// The last tab's picture over the page container, until the live page takes over.
    var cover: LaunchCoverView?
    /// When the picture went up: it stays at most `FixedChoices.launchPictureMaxHold` from here.
    var coverShownAt = ContinuousClock.now
    /// When the picture itself went into the cover: whether it came within the usual hold
    /// (`reportLaunchPicture`) counts from here, not from when the report is made.
    var pictureShownAt: ContinuousClock.Instant?
    /// A fresh search after time away is open over a page (state rules, "Launch and return"): a
    /// submitted search opens a new tab. Only this field does; the pill's loads in its tab.
    var isFreshSearch = false
    /// The tab the restored session showed first on a launch to the last tab (the update intro's
    /// launch screen, `isOnUntouchedLaunchScreen`).
    var restoredTabID: UUID?
    /// Between the page and the open search sheet: the page shows through, sharp and dimmed.
    let frost = FrostView()
    /// What keeps the field's keyboard down at launch: the splash, and an update intro coming up
    /// as the splash ends (docs/research/update-intro.md §3.5). It rises when the last goes.
    var keyboardHolds: Set<LaunchKeyboardHold> = []
    /// The field's keyboard bar items while the keyboard is held (`holdLaunchKeyboard`).
    var heldBarGroups: (leading: [UIBarButtonItemGroup], trailing: [UIBarButtonItemGroup])?
}

/// What holds the launch search's keyboard down (`holdLaunchKeyboard`).
public enum LaunchKeyboardHold: Hashable, Sendable {
    /// The launch splash is over the first screen.
    case splash
    /// An update intro comes up as the splash ends, and is up.
    case updateIntro
}

// MARK: - Launch and return (docs/state-rules.md, "Launch and return")

extension BrowserViewController {
    /// Whether this launch opens with the search field focused.
    var launchOpensSearch: Bool { launchUI.plan.opening != .lastTab }

    /// The launch splash is over the first screen (docs/state-rules.md, "Launch splash"). The
    /// search field still takes focus before the first frame, so typing reaches it and the
    /// `launch` interval means what it always did, but its keyboard stays down: iOS draws the
    /// keyboard above every window of the app, and it would lie over the splash. An empty input
    /// view stands in until `releaseLaunchKeyboard`. Call before the view appears.
    /// A second hold only joins the first: the work is done once, when the first is taken.
    public func holdLaunchKeyboard(_ hold: LaunchKeyboardHold = .splash) {
        let first = launchUI.keyboardHolds.isEmpty
        launchUI.keyboardHolds.insert(hold)
        if hold == .updateIntro { Signposts.signposter.emitEvent(Signposts.updateIntroHold) }
        guard first else { return }
        pill.textField.inputView = UIView()
        // An iPad draws the keyboard's shortcuts bar (undo, paste, dictation) even with no
        // keyboard: it would lie across the splash. It goes with the keyboard and comes back
        // with it. Only where that bar exists: asking for the field's assistant item makes the
        // system's default one, which a phone's first frame paid for nothing (docs/decisions.md,
        // "Launch: the first-frame trims").
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let bar = pill.textField.inputAssistantItem
        launchUI.heldBarGroups = (bar.leadingBarButtonGroups, bar.trailingBarButtonGroups)
        bar.leadingBarButtonGroups = []
        bar.trailingBarButtonGroups = []
        bar.allowsHidingShortcuts = true
    }

    /// The splash is opening (or gone), or the update intro closed: when no hold is left the
    /// keyboard rises if the field still has focus and `reload` asks for it (a command's page
    /// opening asks not to). Releasing a hold that is not held does nothing.
    public func releaseLaunchKeyboard(_ hold: LaunchKeyboardHold = .splash, reload: Bool = true) {
        guard launchUI.keyboardHolds.remove(hold) != nil, launchUI.keyboardHolds.isEmpty else { return }
        pill.textField.inputView = nil
        if let groups = launchUI.heldBarGroups {
            pill.textField.inputAssistantItem.leadingBarButtonGroups = groups.leading
            pill.textField.inputAssistantItem.trailingBarButtonGroups = groups.trailing
            launchUI.heldBarGroups = nil
        }
        if reload { pill.textField.reloadInputViews() }
    }

    // MARK: Update intros (docs/research/update-intro.md §3.4, §3.5)

    /// Still in the launch search as the launch left it, with nothing over it: the field open and
    /// empty, no sheet, gallery or menu up. Typing, a link, closing the field or a navigation all
    /// change one of these (the spec's launch-search token, read as the state it stands for;
    /// docs/decisions.md, "Update intros"). Focus comes back to it as the update intro closes.
    public var isInUntouchedLaunchSearch: Bool {
        launchOpensSearch && isEditingAddress && (pill.textField.text ?? "").isEmpty
            && presentedViewController == nil && !isShowingGallery
    }

    /// Validation step 5, for every opening (owner, 2026-12-07): the screen is as the launch left
    /// it, with nothing over it (no sheet, gallery or menu) and no page load a tapped link or form
    /// started. The launch search open and empty (or the empty search a gone last tab fell back
    /// to), or the last tab's page with the bar resting, still the tab the restore showed. Typing,
    /// closing the search, opening the bar, a new tab or another tab all change it.
    public var isOnUntouchedLaunchScreen: Bool {
        guard presentedViewController == nil, !isShowingGallery, session.pool.tappedNavigations == 0 else { return false }
        if isEditingAddress { return (pill.textField.text ?? "").isEmpty }
        // The launch search was closed.
        guard !launchOpensSearch, let hint = launchUI.plan.hint else { return false }
        // The last tab: its stand-in until the saved session is back, then the tab the restore
        // showed (another one when the saved tab is gone).
        guard let tab = currentTab else { return launchUI.placeholder != nil }
        return tab.id == (launchUI.restoredTabID ?? hint.tabID)
    }

    /// Validation step 6: the launch's one tip slot (`FeatureTips`), so no tip follows the update
    /// intro in the same launch.
    public func claimLaunchTipSlot() -> Bool {
        FeatureTips.claimLaunchSlot()
    }

    /// The update intro closed over an untouched launch search: the field takes focus again if
    /// it lost it, so the keyboard rises under the dissolve.
    public func restoreLaunchSearchFocus() {
        guard isEditingAddress, !pill.textField.isFirstResponder else { return }
        _ = pill.beginEditing()
    }

    /// Before the first layout: the last tab's picture and bar, or the fresh search's frost.
    func prepareLaunch() {
        let plan = launchUI.plan
        view.insertSubview(launchUI.frost, aboveSubview: panes.view)
        launchUI.frost.frame = view.bounds
        launchUI.frost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        launchUI.frost.alpha = 0
        guard let hint = plan.hint, plan.opening != .search else { return }
        launchUI.placeholder = hint
        pill.display(url: hint.url, notSecure: hint.notSecure)
        pill.textField.text = plan.opening == .lastTab ? hint.url.absoluteString : ""
        let cover = LaunchCoverView(frame: webContainer.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webContainer.addSubview(cover)
        launchUI.cover = cover
        launchUI.coverShownAt = .now
        // Background work that holds the main thread waits until the picture has faded to its
        // page (`MainThreadQuiet`; released in `dropLaunchCover`).
        MainThreadQuiet.hold()
        // The hold holds even if the saved session is slow to come back: past it, the frozen
        // picture goes whatever the restore is doing.
        Task { [weak self, weak cover] in
            guard let hold = self?.launchPictureHold else { return }
            try? await Task.sleep(for: hold)
            guard let self, let cover, cover === self.launchUI.cover else { return }
            self.dropLaunchCover(animated: true, reason: "timedOut")
        }
        launchUI.isFreshSearch = plan.opening == .searchOverLastTab
        if launchUI.isFreshSearch { Signposts.signposter.emitEvent(Signposts.freshSearch, "launch") }
    }

    /// Just before the first frame: the picture, if it is decoded by now or within
    /// `FixedChoices.launchPictureWait`; otherwise it fades in the moment it is.
    func showLaunchPicture() {
        guard let cover = launchUI.cover, let picture = launchUI.plan.picture else { return }
        if let image = picture.take(waitingUpTo: FixedChoices.launchPictureWait) {
            // Reported once the first frame is committed (`reportLaunchPictureAtFirstFrame`).
            cover.image = image
            launchUI.pictureShownAt = .now
            return
        }
        Task { [weak self, weak cover] in
            let image = await picture.whenReady()
            guard let self, let cover, cover === self.launchUI.cover, let image else { return }
            cover.alpha = 0
            cover.image = image
            self.launchUI.pictureShownAt = .now
            Motion.animate(Motion.quick) { cover.alpha = 1 }
            self.reportLaunchPicture("late", on: cover)
        }
    }

    /// The first frame is committed: a picture that was in it is reported as `picture`.
    func reportLaunchPictureAtFirstFrame() {
        guard let cover = launchUI.cover, cover.alpha == 1 else { return }
        reportLaunchPicture("picture", on: cover)
    }

    /// `onLaunchPictureShown`, when the cover with its picture is in the window, not hidden, and
    /// no view shown above it in the page container. A picture that came after
    /// `FixedChoices.launchPictureMaxHold` (kept up only by a UI test's longer hold) is `expired`:
    /// without that hold it would never have been seen.
    private func reportLaunchPicture(_ how: String, on cover: LaunchCoverView) {
        let above = (cover.superview?.subviews ?? []).drop { $0 !== cover }.dropFirst()
        guard cover.image != nil, cover.window != nil, !cover.isHidden,
              above.allSatisfy({ $0.isHidden || $0.alpha == 0 }) else { return }
        let shownAt = launchUI.pictureShownAt ?? .now
        let isInTime = shownAt - launchUI.coverShownAt <= FixedChoices.launchPictureMaxHold
        onLaunchPictureShown?(isInTime ? how : "expired")
    }

    /// The restored session is in (`startSession`): the real tab takes over from the placeholder.
    /// The picture stays over the restored page until it has loaded; a hint that no longer matches
    /// (the tab is gone) gives way to search.
    func launchSessionRestored(_ restored: Tab?) {
        let hint = launchUI.placeholder
        launchUI.placeholder = nil
        if hint != nil { launchUI.restoredTabID = currentTab?.id }
        if let hint {
            if let tab = currentTab, tab.id == hint.tabID {
                handOffLaunchCover(to: tab)
            } else {
                dropLaunchCover(animated: true, reason: "dropped")
            }
            if currentTab.map({ session.tabs.isFallback($0.id) }) ?? true {
                // The saved tab is gone (the store was reset): nothing to show behind the bar but
                // the window's fallback (`showTabAfterRestore`).
                pill.display(url: nil)
                launchUI.isFreshSearch = false
                updateButtons()
                updateStartScreen()
                // Not under a sheet that came up meanwhile (a Passport link at launch): its
                // keyboard would cover the sheet on a wide screen.
                if !isEditingAddress, presentedViewController == nil { beginAddressEditing() }
            }
        } else if restored != nil, currentTab === restored, isEditingAddress, launchOpensSearch,
                  (pill.textField.text ?? "").isEmpty {
            // Search came first with no picture (a new window, or the first launch of this
            // build): the restored tab shows through behind it, as a fresh search over it.
            launchUI.isFreshSearch = true
            updateStartScreen()
        }
        updateButtons()
    }

    /// Fades the picture once `tab`'s restored page has loaded (and had a moment to paint and
    /// scroll to where it was), or after `FixedChoices.launchPictureMaxHold`.
    private func handOffLaunchCover(to tab: Tab) {
        guard launchUI.cover != nil else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.launchPictureHandoff, id: signposter.makeSignpostID())
        // The hold counts from the picture going up, not from the restore: a slow database never
        // keeps a frozen picture longer.
        let deadline = launchUI.coverShownAt + launchPictureHold
        Task { [weak self, weak tab] in
            var sawLoading = false
            var reason = "timedOut"
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, let tab, self.launchUI.cover != nil, self.currentTab === tab else {
                    reason = "dropped"
                    break
                }
                if tab.showsPostFrame, let phase = tab.postFrame?.phase {
                    // The frame is the page: it has settled once the embed shows or stands aside.
                    guard phase != .idle, phase != .loading else { continue }
                    reason = "postFrame"
                    break
                }
                if tab.isLoading {
                    sawLoading = true
                    continue
                }
                if tab.loadError != nil || tab.isAwaitingResubmit {
                    reason = "failed"
                    break
                }
                if tab.tier == .live, sawLoading || tab.progress >= 1 {
                    // Painted and scrolled back to where it was: WebKit restores the scroll
                    // position just after the load ends.
                    try? await Task.sleep(for: .milliseconds(100))
                    reason = "loaded"
                    break
                }
            }
            self?.dropLaunchCover(animated: true, reason: reason)
            signposter.endInterval(Signposts.launchPictureHandoff, interval, "\(reason)")
        }
    }

    /// Takes the picture away: a crossfade to the live page, or at once when the page under it is
    /// changing anyway (another tab, a drag).
    func dropLaunchCover(animated: Bool, reason: String = "dropped") {
        guard let cover = launchUI.cover else { return }
        launchUI.cover = nil
        // The decoded picture (about 5 MB) goes with it.
        let plan = launchUI.plan
        launchUI.plan = LaunchPlan(opening: plan.opening, hint: plan.hint)
        guard animated, view.window != nil else {
            MainThreadQuiet.release()
            return cover.removeFromSuperview()
        }
        Motion.animate(Motion.quick, changes: { cover.alpha = 0 }) {
            cover.removeFromSuperview()
            MainThreadQuiet.release()
        }
    }

    /// Keeps the picture over a page the pool attached under it.
    func keepLaunchCoverOnTop() {
        guard let cover = launchUI.cover, cover.superview === webContainer else { return }
        webContainer.bringSubviewToFront(cover)
    }

    /// The bar's state while the placeholder stands in for the last tab (`chromeState`).
    func placeholderState(_ hint: LaunchHint, into state: inout ChromeState) {
        state.hasTab = true
        state.hasPage = true
        state.condition = .loaded
        state.canGoBack = hint.canGoBack
        state.canGoForward = hint.canGoForward
        state.others = hint.others
        state.listCount = hint.others + 1
        let scheme = hint.url.scheme?.lowercased()
        state.isWebPage = scheme == "http" || scheme == "https"
        state.isRecordable = LiveAddressBarData.isRecordable(hint.url)
        // The pill's Site Comments glyph is there from the first frame, as on the page it stands for.
        state.hasCommentThread = hasCommentThread(placeholder: hint.url)
    }

    // MARK: Leaving and coming back

    /// The app is leaving the foreground: remembers the page on screen and its picture for the
    /// next launch, or that there is none. Private pages, splits and the reader leave nothing.
    public func rememberForLaunch(in memory: LaunchMemory) {
        // Left again before the saved session was read: what it remembered still holds.
        if currentTab == nil, launchUI.placeholder != nil { return }
        guard let tab = currentTab, !tab.isPrivate, !session.tabs.isEmpty(tab.id), let url = tab.url,
              !isSplit, !isShowingReader else {
            memory.clear()
            return
        }
        let hint = LaunchHint(
            tabID: tab.id, windowID: session.windowID, url: url, leftAt: Date(), canGoBack: tab.canGoBack,
            canGoForward: tab.canGoForward, others: session.tabs.otherTabCount(besides: tab.id),
            notSecure: tab.security == .notSecure || tab.security == .certificateBypassed
        )
        // The picture is taken now, while the page is still in the window, and written off the
        // main thread; the system gives the write time to finish in the background (and ends it
        // exactly once, on time or when the time runs out).
        let generation = memory.beginSave()
        let work = BackgroundWork.begin("Plain.launchPicture")
        session.pool.snapshot(of: tab, width: webContainer.bounds.width, timeout: LaunchChoices.snapshotTimeout) {
            [weak self] image in
            // No picture (the page did not answer, and no card thumbnail): open to search rather
            // than to a bar over bare paper.
            guard let picture = image ?? self?.session.pool.thumbnails.cachedThumbnail(for: tab.id) else {
                memory.clear(ifCurrent: generation)
                work?.end()
                return
            }
            memory.save(hint, picture: picture, generation: generation)
            Task {
                await memory.waitForWrites()
                work?.end()
            }
        }
    }

    /// Back from the background after `leftAt`: after a long time away a fresh search opens over
    /// the page (`LaunchRules.onReturn`); otherwise everything is exactly as it was.
    public func appDidReturn(awayFrom leftAt: Date, now: Date) {
        let showsPage = currentTab.map { !session.tabs.isEmpty($0.id) } ?? false
        let occupied = isEditingAddress || isShowingGallery || presentedViewController != nil || view.window == nil
            || isPrivateLocked
            || currentTab?.isBusy == true
        guard let opening = LaunchRules.onReturn(awayFrom: leftAt, now: now, showsPage: showsPage, isOccupied: occupied)
        else { return }
        if opening == .searchOverLastTab {
            Signposts.signposter.emitEvent(Signposts.freshSearch, "return")
            launchUI.isFreshSearch = true
            updateStartScreen()
        }
        pill.textField.text = ""
        applyEditingLayout(true, animated: true)
        if !pill.beginEditing() {
            launchUI.isFreshSearch = false
            applyEditingLayout(false, animated: false)
        }
    }

    /// The tab a submitted address loads in: the tab on screen (or a new one), as in Safari and
    /// Chrome (owner, 2026-11-30: "Same tab"). The one exception is the fresh search after time
    /// away (principle 4's exception, docs/research/tab-model-2026-11-30.md): a new tab, so the
    /// page the user came back to stays as it was.
    func tabForSubmittedAddress() -> Tab {
        if launchUI.isFreshSearch, isEditingAddress, let tab = currentTab, !session.tabs.isEmpty(tab.id) {
            // Private stays private. The page is its opener: Back on the new tab's first page
            // closes it and returns there (state rules §8).
            let fresh = session.tabs.newTab(isPrivate: tab.isPrivate, opener: tab)
            show(fresh)
            return fresh
        }
        // An empty pane beside a private page types into a private tab: one window, one mode.
        if currentTab == nil, showsPrivateMode {
            let tab = session.tabs.newTab(isPrivate: true)
            show(tab)
            return tab
        }
        return currentTab ?? openNewTab()
    }
}

/// The last tab's page as it looked when the app left: fitted to the page's width and pinned to
/// its top, as the live page lays out. Takes no touches: they reach the page under it.
final class LaunchCoverView: UIView {
    private let imageView = UIImageView()

    var image: UIImage? {
        get { imageView.image }
        set {
            imageView.image = newValue
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        accessibilityIdentifier = "launchPicture"
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let size = imageView.image?.size, size.width > 0 else { return }
        imageView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width * size.height / size.width)
    }
}

/// The dim over the page while the search sheet is open: the page stays sharp, a step darker
/// (Arc Search dims it about a fifth), so it reads as "still there, tap to go back". Takes no
/// touches: the search sheet above it handles them.
final class FrostView: UIView {
    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = Palette.sheetScrim
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif
