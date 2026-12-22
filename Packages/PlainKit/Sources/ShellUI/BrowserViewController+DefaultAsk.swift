#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

/// The later default-browser asks in one window (docs/decisions.md, "Two later asks for the default
/// browser"). Which ask may show is `DefaultBrowserPrompts.laterAsk()`'s; this holds what this
/// window's start screen and open field make of it.
final class DefaultAskState {
    /// The ask that may show, as last read; `isRead` false: not read yet.
    var ask: DefaultBrowserAsk?
    var isRead = false
    /// The ask this opening of the field shows as a row. Decided before the sheet's first frame and
    /// only ever taken away after it, so no row arrives under a finger; gone for the opening once
    /// something is typed or said.
    var opening: DefaultBrowserAsk?
    /// The row's trip to Settings, until the system's answer.
    var trip: DefaultBrowserStatus.Trip?
    /// The trip ended with Plain as the default: the row says so until the field is used or closed.
    var isDone = false
    /// Counts today for the ask once it has been in sight long enough.
    var seenCheck: Task<Void, Never>?
}

extension BrowserViewController {
    // MARK: What may show

    /// The ask that may show now: read when first needed, then again at each opening of the field,
    /// each return to Plain, a new day, and `DefaultBrowserPrompts.changed`.
    var laterDefaultAsk: DefaultBrowserAsk? {
        if !defaultAsk.isRead { readLaterDefaultAsk() }
        return defaultAsk.ask
    }

    private func readLaterDefaultAsk() {
        defaultAsk.ask = DefaultBrowserPrompts.laterAsk()
        defaultAsk.isRead = true
    }

    /// The ask may have changed: the start screen's card leaves or arrives with its usual motion
    /// (the empty tabs' cards are drawn again), and an open field's row leaves if its ask is over.
    /// `rows` false: a new day began while the field is open, which moves nothing in it.
    func defaultAskMayHaveChanged(rows: Bool = true) {
        // Not read yet: nothing shows it, and a launch to a page never pays for the read.
        if defaultAsk.isRead {
            let before = defaultAsk.ask
            readLaterDefaultAsk()
            if defaultAsk.ask != before {
                updateStartOffer(animated: true)
                scheduleStartLookRefresh()
            }
            noteDefaultAskInSight()
        }
        guard isEditingAddress, rows else { return }
        if isFieldUnderSplash {
            decideDefaultAskOnceMore()
        } else if defaultAsk.opening != nil, defaultAsk.trip == nil, defaultAsk.opening != defaultAsk.ask {
            dropDefaultAskRow()
        }
    }

    /// A regular empty tab whose start screen names no profile: nothing is behind the field, and the
    /// ask is never made in a private tab.
    private var isDefaultAskPlace: Bool {
        guard let tab = currentTab, session.tabs.isEmpty(tab.id), !tab.isPrivate, !showsPrivateMode else { return false }
        return startScreenMessage(private: false, profile: session.tabs.activeProfile) == EmptyTabView.defaultMessage
    }

    // MARK: The row in the field

    /// The field opens: whether this opening has the row, before its first frame.
    func decideDefaultAskForOpening() {
        endDefaultAskRow()
        guard isDefaultAskPlace, (pill.textField.text ?? "").isEmpty else { return }
        readLaterDefaultAsk()
        // The last ask is made beside a link to open, and nowhere else.
        guard let ask = defaultAsk.ask, ask == .first || focusUI.copiedLink.offer(excluding: nil) != nil else { return }
        defaultAsk.opening = ask
    }

    /// Nobody has seen the launch's field yet: the splash, or an intro, is over it.
    private var isFieldUnderSplash: Bool { !launchUI.keyboardHolds.isEmpty }

    /// The saved tabs, the system's answer or a copied link came in while the splash still covers
    /// the launch's field: its opening is decided again. Later, they wait for the next opening.
    func decideDefaultAskOnceMore() {
        guard isEditingAddress, isFieldUnderSplash else { return }
        let before = defaultAsk.opening
        decideDefaultAskForOpening()
        if defaultAsk.opening != before { refreshFocusRowsIfShown() }
    }

    /// The row this opening shows, under Open Copied Link.
    var defaultAskItem: SheetItem? {
        guard isDefaultAskPlace else { return nil }
        if defaultAsk.isDone { return .defaultBrowser(done: true) }
        return defaultAsk.opening == nil || hasLostItsLink ? nil : .defaultBrowser(done: false)
    }

    /// The last ask is made beside a link to open: the link gone (another copy, or too old), so is
    /// the ask. Not while its trip is out, whose answer it waits for.
    private var hasLostItsLink: Bool {
        defaultAsk.opening == .last && defaultAsk.trip == nil && focusUI.copiedLink.offer(excluding: nil) == nil
    }

    /// The copied link changed, before the open field's rows are built again.
    func copiedLinkMayHaveLeftDefaultAsk() {
        if hasLostItsLink { endDefaultAskRow() }
    }

    /// Another window made a second profile: this start screen now names its own, and the open
    /// field's ask goes as the card does.
    func profilesMayHaveEndedDefaultAskRow() {
        guard isEditingAddress, defaultAsk.opening != nil || defaultAsk.isDone, let tab = currentTab,
              session.tabs.isEmpty(tab.id), !tab.isPrivate, !isDefaultAskPlace else { return }
        dropDefaultAskRow()
    }

    /// The field closed, or something was typed: no row for the rest of this opening.
    func endDefaultAskRow() {
        defaultAsk.opening = nil
        defaultAsk.trip = nil
        defaultAsk.isDone = false
    }

    /// The row leaves an empty field that stays open, and the rows under it close the gap.
    func dropDefaultAskRow() {
        guard defaultAsk.opening != nil || defaultAsk.isDone else { return }
        endDefaultAskRow()
        sheet.closesGap()
        refreshFocusRowsIfShown()
    }

    /// The row was tapped: Settings opens, and the sheet stays for the way back. The ask ends only
    /// once Settings opened.
    func openDefaultAskRow() {
        guard isEditingAddress, let ask = defaultAsk.opening else { return }
        focusUI.dictation.stop()
        let trip = DefaultBrowserPrompts.beginTrip()
        if !trip.isRepeat || defaultAsk.trip == nil { defaultAsk.trip = trip }
        DefaultBrowserPrompts.openSettings(for: ask, trip: trip) { [weak self] in
            guard let self, defaultAsk.trip == trip else { return }
            defaultAsk.trip = nil
        }
    }

    /// The row's close button: this ask is over, in every window. The field and its keyboard stay.
    func closeDefaultAskRow() {
        guard let ask = defaultAsk.opening else { return }
        Signposts.signposter.emitEvent(Signposts.defaultBrowserCardClose, "row")
        dropDefaultAskRow()
        DefaultBrowserPrompts.endAsk(ask)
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
            defaultAsk.opening = nil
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
        guard defaultAsk.ask != nil else { return }
        defaultAsk.seenCheck = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.defaultBrowserAskInSight)
            guard !Task.isCancelled, let self else { return }
            defaultAsk.seenCheck = nil
            if let ask = defaultAskInSight { DefaultBrowserPrompts.noteAskSeen(ask) }
        }
    }

    /// The ask on screen at this moment, if any.
    var defaultAskInSight: DefaultBrowserAsk? {
        guard view.window?.windowScene?.activationState == .foregroundActive, presentedViewController == nil,
              !isShowingGallery, !addressBarIsCovered, launchUI.keyboardHolds.isEmpty else { return nil }
        if isEditingAddress {
            return defaultAsk.trip == nil && sheet.showsDefaultBrowserAsk ? defaultAsk.opening : nil
        }
        let start = tabsUI.start
        return start.offer != nil && !start.isHidden && !start.isReceded ? laterDefaultAsk : nil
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
