#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import os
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
    /// When the picture went up.
    var coverShownAt = ContinuousClock.now
    /// What keeps the picture until the live page can take over (`PictureHold`, `LaunchHoldRules`).
    var hold: PictureHold?
    /// A post's picture held over its new tab (opened from Messages or a proof): a navigation of
    /// the person's ends it as it ends the launch picture.
    var postHolds: [PictureHold] = []
    /// The handoff's signpost interval, from the session's return to the picture's going.
    var handoffInterval: OSSignpostIntervalState?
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
    /// The start screen's pictures, its card's and the relief's, wait for the launch's keyboard
    /// (`letImprintsIn`).
    var imprintsWait = false
    /// Someone asked for them meanwhile.
    var imprintsAsked = false
    var keyboardShown: NSObjectProtocol?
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
    var launchOpensSearch: Bool { launchUI.plan.opening != .lastTab && !Self.skipsLaunchSearch }

    /// Isolated Debug runs with `-PlainNoLaunchSearch` start without the launch search (the hold
    /// tests): no keyboard ever comes up, so none can be left drawn by a simulator on a Mac with no
    /// real keyboard (docs/testing.md, "A keyboard with no first responder").
    static let skipsLaunchSearch: Bool = {
        #if DEBUG
        TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainNoLaunchSearch")
        #else
        false
        #endif
    }()

    /// The launch splash is over the first screen (docs/state-rules.md, "Launch splash"). The
    /// search field still takes focus before the first frame, so typing reaches it and the
    /// `launch` interval means what it always did, but its keyboard stays down: iOS draws the
    /// keyboard above every window of the app, and it would lie over the splash. An empty input
    /// view stands in until `releaseLaunchKeyboard`. Call before the view appears.
    /// A second hold only joins the first: the work is done once, when the first is taken.
    public func holdLaunchKeyboard(_ hold: LaunchKeyboardHold = .splash) {
        let first = launchUI.keyboardHolds.isEmpty
        launchUI.keyboardHolds.insert(hold)
        if hold == .splash { launchUI.imprintsWait = true }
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

    /// An update intro comes in after the keyboard was given back (a late check, or a return to
    /// Plain): the keyboard goes down under it now, and the field keeps its focus, so closing
    /// the intro (`releaseLaunchKeyboard(.updateIntro)`) brings it back as a launch's does.
    public func holdKeyboardForLateUpdateIntro() {
        holdLaunchKeyboard(.updateIntro)
        pill.textField.reloadInputViews()
    }

    /// The splash is opening (or gone), or the update intro closed: when no hold is left the
    /// keyboard rises if the field still has focus and `reload` asks for it (a command's page
    /// opening asks not to). Releasing a hold that is not held does nothing.
    public func releaseLaunchKeyboard(_ hold: LaunchKeyboardHold = .splash, reload: Bool = true) {
        // The saved tabs are late: the field's rows are settled before anyone can touch them.
        if currentTab == nil {
            decideDefaultAskOnceMore()
            if defaultAsk.isInField { sheet.applyPendingNow() }
        }
        guard launchUI.keyboardHolds.remove(hold) != nil else { return }
        if hold == .splash { letImprintsInAfterKeyboard() }
        guard launchUI.keyboardHolds.isEmpty else { return }
        pill.textField.inputView = nil
        if let groups = launchUI.heldBarGroups {
            pill.textField.inputAssistantItem.leadingBarButtonGroups = groups.leading
            pill.textField.inputAssistantItem.trailingBarButtonGroups = groups.trailing
            launchUI.heldBarGroups = nil
        }
        if reload { pill.textField.reloadInputViews() }
        // The field is in sight from now on.
        noteDefaultAskInSight()
    }

    /// The keyboard of the launch comes first; the start screen's pictures are made once it is up.
    /// Never on the notification alone: with a hardware keyboard none comes.
    private func letImprintsInAfterKeyboard() {
        launchUI.keyboardShown = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.letImprintsIn() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.launchReliefDelay) { [weak self] in self?.letImprintsIn() }
    }

    private func letImprintsIn() {
        guard launchUI.imprintsWait else { return }
        launchUI.imprintsWait = false
        if let shown = launchUI.keyboardShown { NotificationCenter.default.removeObserver(shown) }
        launchUI.keyboardShown = nil
        let asked = launchUI.imprintsAsked
        launchUI.imprintsAsked = false
        guard asked else { return }
        refreshStartLook()
        scheduleGalleryPrewarm()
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

    /// An update intro tried again on a return to Plain (`UpdateIntroAttempt.resume`): nothing is
    /// over the browser (no sheet, gallery or menu) and nothing is being typed. Whatever page or
    /// search the person left is fine: the intro covers it and gives it back as it was. Never over
    /// private tabs: their lock screen lies above every window, so the intro would be spent unseen.
    public var isCalmForUpdateIntro: Bool {
        presentedViewController == nil && !isShowingGallery && !showsPrivateContent
            && (!isEditingAddress || (pill.textField.text ?? "").isEmpty)
    }

    /// Validation step 6: the launch's one tip slot (`FeatureTips`), so no tip follows the update
    /// intro in the same launch.
    public func claimLaunchTipSlot() -> Bool {
        FeatureTips.claimLaunchSlot()
    }

    /// The update intro closed over an untouched launch search: the field takes focus again if
    /// it lost it, so the keyboard rises under the dissolve.
    public func restoreLaunchSearchFocus() {
        guard isEditingAddress, !pill.textField.isFirstResponder, !addressBarIsCovered else { return }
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
        // It holds until the live page can take over, never to a blank page (`PictureHold`): a
        // slow restore eases it back, a session that never comes back lets it go.
        let hold = PictureHold(cover: cover, tab: nil, pool: session.pool, shownAt: launchUI.coverShownAt, arrivedAt: nil)
        launchUI.hold = hold
        hold.run(isCurrent: { [weak self] tab in self?.currentTab === tab }) { [weak self, weak hold] reason in
            guard let self, let hold, hold === self.launchUI.hold else { return }
            let noTab = currentTab.map { session.tabs.isFallback($0.id) } ?? true
            self.dropLaunchCover(animated: true, reason: reason?.rawValue ?? "dropped")
            // The saved session never came back: search, never a bare page with no tab behind it.
            if reason == .neverStarted, noTab, !isEditingAddress, presentedViewController == nil { beginAddressEditing() }
        }
        launchUI.isFreshSearch = plan.opening == .searchOverLastTab
        if launchUI.isFreshSearch { Signposts.signposter.emitEvent(Signposts.freshSearch, "launch") }
    }

    /// Just before the first frame: the picture, if it is decoded by now or within
    /// `FixedChoices.launchPictureWait`; otherwise it fades in the moment it is.
    func showLaunchPicture() {
        guard let cover = launchUI.cover, let picture = launchUI.plan.picture else {
            launchUI.hold?.paperUntilPicture()
            #if DEBUG
            launchUI.cover?.accessibilityValue = "noPicture save=[\(LaunchDiagnostics.lastSave)]"
            #endif
            return
        }
        #if DEBUG
        let save = LaunchDiagnostics.lastSave
        let shownAt = ContinuousClock.now
        #endif
        if let image = picture.take(waitingUpTo: FixedChoices.launchPictureWait) {
            cover.image = image
            #if DEBUG
            cover.accessibilityValue = "take=ready \(picture.diagnostic) save=[\(save)]"
            #endif
            return
        }
        // Not decoded in time: the paper until it comes.
        launchUI.hold?.paperUntilPicture()
        #if DEBUG
        cover.accessibilityValue = "take=timedOut \(picture.diagnostic) save=[\(save)]"
        #endif
        Task { [weak self, weak cover] in
            let image = await picture.whenReady()
            #if DEBUG
            cover?.accessibilityValue = "take=timedOut late=\(image == nil ? "none" : "\(LaunchDiagnostics.ms(ContinuousClock.now - shownAt))ms") "
                + "\(picture.diagnostic) coverKept=\(cover != nil && cover === self?.launchUI.cover) save=[\(save)]"
            #endif
            guard let self, let cover, cover === self.launchUI.cover, let image else { return }
            cover.alpha = 0
            cover.image = image
            let strength = self.launchUI.hold?.pictureAlpha ?? 1
            Motion.animate(Motion.quick) { cover.alpha = strength }
        }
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
                // keyboard would cover the sheet on a wide screen. A test that launches with no
                // search (`skipsLaunchSearch`) gets none here either.
                if !isEditingAddress, presentedViewController == nil, !Self.skipsLaunchSearch { beginAddressEditing() }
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

    /// The restored tab is under the picture: the hold now waits for its page (`PictureHold`).
    private func handOffLaunchCover(to tab: Tab) {
        guard launchUI.cover != nil, let hold = launchUI.hold else { return }
        let signposter = Signposts.signposter
        launchUI.handoffInterval = signposter.beginInterval(Signposts.launchPictureHandoff, id: signposter.makeSignpostID())
        hold.arrive(tab)
    }

    /// Takes the picture away: a crossfade to the live page, or at once when the page under it is
    /// changing anyway (another tab, a drag).
    func dropLaunchCover(animated: Bool, reason: String = "dropped") {
        // The person went somewhere: a post's picture held over its tab goes too.
        let posts = launchUI.postHolds
        launchUI.postHolds = []
        posts.forEach { $0.endNow() }
        guard let cover = launchUI.cover else { return }
        launchUI.cover = nil
        if let interval = launchUI.handoffInterval {
            Signposts.signposter.endInterval(Signposts.launchPictureHandoff, interval, "\(reason)")
            launchUI.handoffInterval = nil
        }
        let hold = launchUI.hold
        launchUI.hold = nil
        hold?.cancel()
        cover.isUserInteractionEnabled = false
        cover.isAccessibilityElement = false
        // The decoded picture (about 5 MB) goes with it.
        let plan = launchUI.plan
        launchUI.plan = LaunchPlan(opening: plan.opening, hint: plan.hint)
        guard animated, view.window != nil else {
            MainThreadQuiet.release()
            return cover.removeFromSuperview()
        }
        Motion.animate(Motion.quick, changes: { cover.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) {
            cover.removeFromSuperview()
            MainThreadQuiet.release()
        })
    }

    /// Keeps the picture over a page the pool attached under it.
    func keepLaunchCoverOnTop() {
        guard let cover = launchUI.cover, cover.superview === webContainer else { return }
        // The paper under it first (no picture yet, or eased), then the picture.
        launchUI.hold?.raiseBacking()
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
        let remembered = memory.hint
        let same = remembered.map { $0.tabID == tab.id && $0.url == url && !$0.picture.isEmpty } ?? false
        // A remembered picture still stands for the page (the launch's, or a post's card): it stays
        // the one remembered, never the pale version or a snapshot of the page under it.
        let holdUp = launchUI.cover != nil || !launchUI.postHolds.isEmpty
        let generation = memory.beginSave()
        let work = BackgroundWork.begin("Plain.launchPicture")
        #if DEBUG
        LaunchDiagnostics.startSave()
        LaunchDiagnostics.noteSave("work=\(work == nil ? "none" : "held") hold=\(holdUp ? "up" : "no") same=\(same)")
        #endif
        Task { [weak self] in
            // A picture only of a page that has painted (its first contentful paint, asked of the
            // page as it is now; a paint before the ask counts).
            // A post frame is the page: it has drawn once its embed is in or stood aside.
            let frameReady = tab.showsPostFrame && tab.postFrame.map { $0.phase != .idle && $0.phase != .loading } == true
            let painted: Bool
            if holdUp {
                painted = false
            } else if tab.showsPostFrame {
                painted = frameReady
            } else {
                painted = await self?.session.pool.firstPaint(in: tab, contentfulOnly: true, limitMs: LaunchChoices.paintAskMs) ?? false
            }
            let choice = LaunchSaveRules.choose(shows: true, painted: painted, holdUp: holdUp, sameAsRemembered: same)
            #if DEBUG
            LaunchDiagnostics.noteSave("painted=\(painted) choice=\(choice)")
            #endif
            switch choice {
            case .snapshot:
                self?.saveLaunchPicture(of: tab, hint: hint, generation: generation, in: memory, work: work)
            case .keep:
                memory.keep(leftAt: hint.leftAt, generation: generation)
                work?.end()
            case .hintOnly:
                memory.saveHintOnly(hint, generation: generation)
                await memory.waitForWrites()
                work?.end()
            case .clear:
                memory.clear()
                work?.end()
            }
        }
    }

    /// The painted page's picture, for the next launch's first frame.
    private func saveLaunchPicture(of tab: Tab, hint: LaunchHint, generation: Int, in memory: LaunchMemory, work: BackgroundWork?) {
        // The picture is taken now, while the page is still in the window, and written off the
        // main thread; the system gives the write time to finish in the background (and ends it
        // exactly once, on time or when the time runs out).
        session.pool.snapshot(of: tab, width: webContainer.bounds.width, timeout: LaunchChoices.snapshotTimeout) {
            [weak self] image in
            #if DEBUG
            LaunchDiagnostics.noteSave(image != nil ? "shot colour=\(LaunchDiagnostics.colour(of: image)) hold=\(self?.launchUI.cover != nil ? "up" : "no")" : "noShot")
            #endif
            // No picture (the page did not answer, and no card thumbnail): open to search rather
            // than to a bar over bare paper.
            guard let picture = image ?? self?.session.pool.thumbnails.cachedThumbnail(for: tab.id) else {
                #if DEBUG
                LaunchDiagnostics.noteSave("noPictureCleared")
                #endif
                memory.clear(ifCurrent: generation)
                work?.end()
                return
            }
            memory.save(hint, picture: picture, generation: generation)
            Task {
                await memory.waitForWrites()
                #if DEBUG
                LaunchDiagnostics.noteSave("workEnded")
                #endif
                work?.end()
            }
        }
    }

    /// Back from the background after `leftAt`: after a long time away a fresh search opens over
    /// the page (`LaunchRules.onReturn`); otherwise everything is exactly as it was.
    public func appDidReturn(awayFrom leftAt: Date, now: Date) {
        let showsPage = currentTab.map { !session.tabs.isEmpty($0.id) } ?? false
        let occupied = isEditingAddress || isShowingGallery || presentedViewController != nil || view.window == nil
            || isMessagesSurfaceOpen || postViewerCoversTheBar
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
