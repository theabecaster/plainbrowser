#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import os
import UIKit
import WebEngine

/// What a cold launch opens to, decided before the browser is built (`LaunchRules.opening`).
public struct LaunchPlan {
    public let opening: OpeningScreen
    public let hint: LaunchHint?
    public let picture: LaunchPicture?

    public init(opening: OpeningScreen, hint: LaunchHint? = nil, picture: LaunchPicture? = nil) {
        self.opening = hint == nil ? .search : opening
        self.hint = hint
        self.picture = picture
    }

    /// Search first, keyboard up, no tab behind it (first run, no tabs, a link from another app).
    public static let search = LaunchPlan(opening: .search)
}

final class LaunchUIState {
    var plan = LaunchPlan.search
    /// The last tab as it was, until the restored session gives the screen a real tab, so nothing in the chrome
    /// moves when the page arrives.
    var placeholder: LaunchHint?
    var cover: LaunchCoverView?
    var coverShownAt = ContinuousClock.now
    var hold: PictureHold?
    /// Posts' pictures held over their new tabs: a navigation of the person's ends them too.
    var postHolds: [PictureHold] = []
    /// From the session's return to the picture's going.
    var handoffInterval: OSSignpostIntervalState?
    /// A fresh search after time away is open over a page: only a search submitted from it opens a new tab.
    var isFreshSearch = false
    /// The tab the restored session showed first on a launch to the last tab.
    var restoredTabID: UUID?
    let frost = FrostView()
    /// The launch field's keyboard rises when the last hold goes.
    var keyboardHolds: Set<LaunchKeyboardHold> = []
    var heldBarGroups: (leading: [UIBarButtonItemGroup], trailing: [UIBarButtonItemGroup])?
    /// The start screen's pictures wait for the launch's keyboard (`letImprintsIn`).
    var imprintsWait = false
    var imprintsAsked = false
    var keyboardShown: NSObjectProtocol?
}

public enum LaunchKeyboardHold: Hashable, Sendable {
    case splash
    /// An update intro comes up as the splash ends, and is up.
    case updateIntro
}

// MARK: - Launch and return (docs/state-rules.md, "Launch and return")

extension BrowserViewController {
    var launchOpensSearch: Bool { launchUI.plan.opening != .lastTab && !Self.skipsLaunchSearch }

    /// `-PlainNoLaunchSearch` (isolated Debug runs): no keyboard ever comes up, so a simulator with no real
    /// keyboard can't leave one drawn (docs/testing.md, "A keyboard with no first responder").
    static let skipsLaunchSearch: Bool = {
        #if DEBUG
        TestIsolation.isActive && ProcessInfo.processInfo.arguments.contains("-PlainNoLaunchSearch")
        #else
        false
        #endif
    }()

    /// Call before the view appears. The search field still takes focus before the first frame, so typing reaches it,
    /// but an empty input view stands in for its keyboard: iOS draws the keyboard above every window of the app, and
    /// it would lie over the splash (docs/state-rules.md, "Launch splash").
    public func holdLaunchKeyboard(_ hold: LaunchKeyboardHold = .splash) {
        let first = launchUI.keyboardHolds.isEmpty
        launchUI.keyboardHolds.insert(hold)
        if hold == .splash { launchUI.imprintsWait = true }
        if hold == .updateIntro { Signposts.signposter.emitEvent(Signposts.updateIntroHold) }
        guard first else { return }
        pill.textField.inputView = UIView()
        // An iPad draws the keyboard's shortcuts bar even with no keyboard. Only where that bar exists: asking for
        // the field's assistant item costs a phone's first frame (docs/decisions.md, "Launch: the first-frame
        // trims").
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        let bar = pill.textField.inputAssistantItem
        launchUI.heldBarGroups = (bar.leadingBarButtonGroups, bar.trailingBarButtonGroups)
        bar.leadingBarButtonGroups = []
        bar.trailingBarButtonGroups = []
        bar.allowsHidingShortcuts = true
    }

    /// An update intro comes in after the keyboard was given back: the keyboard goes down under it, and the field
    /// keeps its focus, so `releaseLaunchKeyboard(.updateIntro)` brings it back.
    public func holdKeyboardForLateUpdateIntro() {
        holdLaunchKeyboard(.updateIntro)
        pill.textField.reloadInputViews()
    }

    /// When no hold is left the keyboard rises if the field still has focus and `reload` asks for it. Releasing a
    /// hold that is not held does nothing.
    public func releaseLaunchKeyboard(_ hold: LaunchKeyboardHold = .splash, reload: Bool = true) {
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
        noteDefaultAskInSight()
    }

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

    /// The launch search is open and empty, with nothing over it (docs/decisions.md, "Update intros").
    public var isInUntouchedLaunchSearch: Bool {
        launchOpensSearch && isEditingAddress && (pill.textField.text ?? "").isEmpty
            && presentedViewController == nil && !isShowingGallery
    }

    /// Nothing is over the screen and no page load was started by a tapped link or form: the launch search open and
    /// empty, or the last tab's page with the bar resting.
    public var isOnUntouchedLaunchScreen: Bool {
        guard presentedViewController == nil, !isShowingGallery, session.pool.tappedNavigations == 0 else { return false }
        if isEditingAddress { return (pill.textField.text ?? "").isEmpty }
        guard !launchOpensSearch, let hint = launchUI.plan.hint else { return false }
        // The last tab's stand-in until the saved session is back, then the tab the restore showed.
        guard let tab = currentTab else { return launchUI.placeholder != nil }
        return tab.id == (launchUI.restoredTabID ?? hint.tabID)
    }

    /// Whether an update intro may be tried again on a return to Plain. Never over private tabs: their lock screen
    /// lies above every window, so the intro would be spent unseen.
    public var isCalmForUpdateIntro: Bool {
        presentedViewController == nil && !isShowingGallery && !showsPrivateContent
            && (!isEditingAddress || (pill.textField.text ?? "").isEmpty)
    }

    /// So no tip follows the update intro in the same launch.
    public func claimLaunchTipSlot() -> Bool {
        FeatureTips.claimLaunchSlot()
    }

    /// The field takes focus again if it lost it, so the keyboard rises under the intro's dissolve.
    public func restoreLaunchSearchFocus() {
        guard isEditingAddress, !pill.textField.isFirstResponder, !addressBarIsCovered else { return }
        _ = pill.beginEditing()
    }

    /// Before the first layout.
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
        // Background work that holds the main thread waits until the picture is gone (`dropLaunchCover`).
        MainThreadQuiet.hold()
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

    /// Just before the first frame: waits for the decode at most `FixedChoices.launchPictureWait`; a later picture
    /// fades in.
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

    /// The real tab takes over from the placeholder. A hint that does not match (the tab is gone) gives way to search.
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
                pill.display(url: nil)
                launchUI.isFreshSearch = false
                updateButtons()
                updateStartScreen()
                // Not under a sheet that came up meanwhile: the keyboard would cover it on a wide screen.
                if !isEditingAddress, presentedViewController == nil, !Self.skipsLaunchSearch { beginAddressEditing() }
            }
        } else if restored != nil, currentTab === restored, isEditingAddress, launchOpensSearch,
                  (pill.textField.text ?? "").isEmpty {
            // Search came first with no picture: the restored tab shows through behind it.
            launchUI.isFreshSearch = true
            updateStartScreen()
        }
        updateButtons()
    }

    private func handOffLaunchCover(to tab: Tab) {
        guard launchUI.cover != nil, let hold = launchUI.hold else { return }
        let signposter = Signposts.signposter
        launchUI.handoffInterval = signposter.beginInterval(Signposts.launchPictureHandoff, id: signposter.makeSignpostID())
        hold.arrive(tab)
    }

    /// At once when the page under it is changing anyway (another tab, a drag).
    func dropLaunchCover(animated: Bool, reason: String = "dropped") {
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

    func keepLaunchCoverOnTop() {
        guard let cover = launchUI.cover, cover.superview === webContainer else { return }
        launchUI.hold?.raiseBacking()
        webContainer.bringSubviewToFront(cover)
    }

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
        // From the first frame, as on the page it stands for.
        state.hasCommentThread = hasCommentThread(placeholder: hint.url)
    }

    // MARK: Leaving and coming back

    /// Remembers the page on screen and its picture for the next launch. Private pages, splits and the reader leave
    /// nothing.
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
        // A picture that still stands for the page stays the one remembered, never the eased version or a snapshot
        // of the page under it.
        let holdUp = launchUI.cover != nil || !launchUI.postHolds.isEmpty
        let generation = memory.beginSave()
        let work = BackgroundWork.begin("Plain.launchPicture")
        #if DEBUG
        LaunchDiagnostics.startSave()
        LaunchDiagnostics.noteSave("work=\(work == nil ? "none" : "held") hold=\(holdUp ? "up" : "no") same=\(same)")
        #endif
        Task { [weak self] in
            // Only a page that has painted. A post frame has drawn once its embed is in or stood aside.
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

    private func saveLaunchPicture(of tab: Tab, hint: LaunchHint, generation: Int, in memory: LaunchMemory, work: BackgroundWork?) {
        // Taken while the page is still in the window, and written off the main thread.
        session.pool.snapshot(of: tab, width: webContainer.bounds.width, timeout: LaunchChoices.snapshotTimeout) {
            [weak self] image in
            #if DEBUG
            LaunchDiagnostics.noteSave(image != nil ? "shot colour=\(LaunchDiagnostics.colour(of: image)) hold=\(self?.launchUI.cover != nil ? "up" : "no")" : "noShot")
            #endif
            // No picture: open to search rather than to a bar over bare paper.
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

    /// After a long time away a fresh search opens over the page (`LaunchRules.onReturn`).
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

    /// The tab on screen, but for the fresh search after time away: a new tab, so the page the user came back to
    /// stays.
    func tabForSubmittedAddress() -> Tab {
        if launchUI.isFreshSearch, isEditingAddress, let tab = currentTab, !session.tabs.isEmpty(tab.id) {
            // The page is its opener: Back on the new tab's first page returns there.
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

/// Pinned to the page's top, as the live page lays out. Touches reach the page under it.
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

/// Dims the page while the search sheet is open. The search sheet above it handles the touches.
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
