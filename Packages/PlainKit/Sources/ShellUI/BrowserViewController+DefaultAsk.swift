#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// The later default-browser ask in one window (docs/decisions.md, "The default-browser reminder
/// really shows"). Whether it may show is `DefaultBrowserPrompts.laterAsk()`'s; this holds what this
/// window's start screen and open field make of it.
final class DefaultAskState {
    /// Whether the ask may show; the package tests stand a kept phone in here.
    var read: () -> Bool = { DefaultBrowserPrompts.laterAsk() == .shows }
    /// The ask may show, as last read; `isRead` false: not read yet.
    var mayShow = false
    var isRead = false
    /// This opening of the field shows the ask as a row. Decided before the sheet's first frame and
    /// only ever taken away after it, so no row arrives under a finger; gone for the opening once
    /// something is typed or said.
    var isInField = false
    /// The row's trip to Settings, until the system's answer.
    var trip: DefaultBrowserStatus.Trip?
    /// The trip ended with Plain as the default: the row says so until the field is used or closed.
    var isDone = false
    /// Counts today for the ask once it has been in sight long enough.
    var seenCheck: Task<Void, Never>?
}

extension BrowserViewController {
    // MARK: What may show

    /// Whether the ask may show now: read when first needed, then again at each opening of the field,
    /// each return to Plain, a new day, and `DefaultBrowserPrompts.changed`.
    var mayShowDefaultAsk: Bool {
        if !defaultAsk.isRead { readDefaultAsk() }
        return defaultAsk.mayShow
    }

    private func readDefaultAsk() {
        defaultAsk.mayShow = defaultAsk.read()
        defaultAsk.isRead = true
    }

    /// The ask may have changed: the start screen's card leaves or arrives with its usual motion
    /// (the empty tabs' cards are drawn again), and an open field's row leaves if its ask is over.
    /// `rows` false: a new day began while the field is open, which moves nothing in it.
    func defaultAskMayHaveChanged(rows: Bool = true) {
        // Not read yet: nothing shows it, and a launch to a page never pays for the read.
        if defaultAsk.isRead {
            let before = defaultAsk.mayShow
            readDefaultAsk()
            if defaultAsk.mayShow != before {
                updateStartOffer(animated: true)
                scheduleStartLookRefresh()
            }
            noteDefaultAskInSight()
        }
        guard isEditingAddress, rows else { return }
        if isFieldUnderSplash {
            decideDefaultAskOnceMore()
        } else if defaultAsk.isInField, defaultAsk.trip == nil, !defaultAsk.mayShow {
            dropDefaultAskRow()
        }
    }

    /// The empty field of a regular tab, in any profile: over a start screen, or the fresh search
    /// Plain opens by itself after hours away, where nobody was reading the page behind it. Never the
    /// field a person opens from a page, and never in a private tab.
    private var isDefaultAskPlace: Bool {
        guard !showsPrivateMode else { return false }
        // The launch's own search, its tab not in yet: an empty one, or a fresh search over the saved one.
        guard let tab = currentTab else { return launchOpensSearch }
        return !tab.isPrivate && (launchUI.isFreshSearch || session.tabs.isEmpty(tab.id))
    }

    // MARK: The row in the field

    /// The field opens: whether this opening has the row, before its first frame.
    /// Under the launch splash it waits for the tab (`startSession`), or for the splash to go
    /// (`releaseLaunchKeyboard`): the row adds no read before the first frame.
    func decideDefaultAskForOpening() {
        guard currentTab != nil || !isFieldUnderSplash else { return endDefaultAskRow() }
        decideDefaultAsk()
    }

    private func decideDefaultAsk() {
        endDefaultAskRow()
        defer { logDefaultAsk() }
        guard isDefaultAskPlace, (pill.textField.text ?? "").isEmpty else { return }
        readDefaultAsk()
        defaultAsk.isInField = defaultAsk.mayShow
    }

    /// Why the ask shows here or not, for a sysdiagnose (`DefaultBrowserPrompts.logLaterAsk`).
    func logDefaultAsk() {
        let place: DefaultBrowserPrompts.LaterAskPlace = if defaultAsk.isInField {
            .row
        } else if isDefaultAskPlace {
            isEditingAddress ? .openField : tabsUI.start.offer != nil ? .card : .closedField
        } else {
            showsPrivateMode || currentTab?.isPrivate == true ? .private : .page
        }
        DefaultBrowserPrompts.logLaterAsk(place: place)
    }

    /// Nobody has seen the launch's field yet: the splash, or an intro, is over it.
    private var isFieldUnderSplash: Bool { !launchUI.keyboardHolds.isEmpty }

    /// The saved tabs or the system's answer came in while the splash still covers the launch's field,
    /// or the splash goes before the tabs came: its opening is decided again. Later, they wait for the next opening.
    func decideDefaultAskOnceMore() {
        guard isEditingAddress, isFieldUnderSplash else { return }
        let before = defaultAsk.isInField
        decideDefaultAsk()
        if defaultAsk.isInField != before { refreshFocusRowsIfShown() }
    }

    /// The row this opening shows, under Open Copied Link.
    var defaultAskItem: SheetItem? {
        guard isDefaultAskPlace, defaultAsk.isDone || defaultAsk.isInField else { return nil }
        return .defaultBrowser(done: defaultAsk.isDone)
    }

    /// The field closed, or something was typed: no row for the rest of this opening.
    func endDefaultAskRow() {
        defaultAsk.isInField = false
        defaultAsk.trip = nil
        defaultAsk.isDone = false
    }

    /// The row leaves an empty field that stays open, and the rows under it close the gap.
    func dropDefaultAskRow() {
        guard defaultAsk.isInField || defaultAsk.isDone else { return }
        endDefaultAskRow()
        sheet.closesGap()
        refreshFocusRowsIfShown()
    }

    /// The row was tapped: Settings opens, and the sheet stays for the way back. The ask ends only
    /// once Settings opened.
    func openDefaultAskRow() {
        guard isEditingAddress, defaultAsk.isInField else { return }
        focusUI.dictation.stop()
        let trip = DefaultBrowserPrompts.beginTrip()
        if !trip.isRepeat || defaultAsk.trip == nil { defaultAsk.trip = trip }
        DefaultBrowserPrompts.openSettings(for: trip) { [weak self] in
            guard let self, defaultAsk.trip == trip else { return }
            defaultAsk.trip = nil
        }
    }

    /// The row's close button: this ask is over, in every window. The field and its keyboard stay.
    func closeDefaultAskRow() {
        guard defaultAsk.isInField else { return }
        Signposts.signposter.emitEvent(Signposts.defaultBrowserCardClose, "row")
        dropDefaultAskRow()
        DefaultBrowserPrompts.endAsk()
    }

    /// Plain is in front again: a trip gets its answer. Yes: the row says so. No, or no answer: the
    /// ask is over, and the row leaves with no comment.
    private func defaultAskSceneDidActivate() {
        noteDefaultAskInSight()
        guard let trip = defaultAsk.trip else { return }
        Task { [weak self] in
            let answer = await DefaultBrowserPrompts.answer(to: trip)
            guard let self, isEditingAddress, defaultAsk.trip == trip else { return }
            guard answer == .isDefault else { return dropDefaultAskRow() }
            // The ask itself is over: news of that (iOS can say late that Settings opened) leaves
            // the row saying so.
            defaultAsk.isInField = false
            defaultAsk.trip = nil
            defaultAsk.isDone = true
            refreshFocusRowsIfShown()
            Haptic.success.play(in: view)
            UIAccessibility.post(notification: .announcement, argument: DefaultBrowserPrompts.doneTitle)
        }
    }

    // MARK: The days it was seen

    /// The row or the card may be on screen: today counts once it has been in sight for a moment.
    func noteDefaultAskInSight() {
        defaultAsk.seenCheck?.cancel()
        defaultAsk.seenCheck = nil
        guard defaultAsk.mayShow else { return }
        defaultAsk.seenCheck = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.defaultBrowserAskInSight)
            guard !Task.isCancelled, let self else { return }
            defaultAsk.seenCheck = nil
            if isDefaultAskInSight { DefaultBrowserPrompts.noteAskSeen() }
        }
    }

    /// The ask is on screen at this moment.
    var isDefaultAskInSight: Bool {
        guard view.window?.windowScene?.activationState == .foregroundActive, presentedViewController == nil,
              !isShowingGallery, !addressBarIsCovered, launchUI.keyboardHolds.isEmpty else { return false }
        if isEditingAddress {
            return defaultAsk.trip == nil && defaultAsk.isInField && sheet.showsDefaultBrowserAsk
        }
        let start = tabsUI.start
        return start.offer != nil && !start.isHidden && !start.isReceded && mayShowDefaultAsk
    }

    // MARK: Watching

    func observeDefaultAsk() {
        sheet.onCloseDefaultBrowser = { [weak self] in self?.closeDefaultAskRow() }
        sheet.onRowsRested = { [weak self] in self?.noteDefaultAskInSight() }
        let center = NotificationCenter.default
        // An ask ended, in any window, or the system said whether Plain is the default.
        center.addObserver(forName: DefaultBrowserPrompts.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultAskMayHaveChanged() }
        }
        center.addObserver(forName: UIApplication.significantTimeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultAskMayHaveChanged(rows: false) }
        }
        // Not will-enter-foreground: an iPad can keep Plain in sight beside Settings.
        center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] note in
            let scene = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let own = self.viewIfLoaded?.window?.windowScene, scene == ObjectIdentifier(own) else { return }
                self.defaultAskSceneDidActivate()
            }
        }
    }
}
#endif
