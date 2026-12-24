#if canImport(UIKit)
import BrowserCore
import DesignSystem
import TabGalleryUI
import UIKit

// MARK: - The start screen in the paper: a new tab's is made, search presses it in

/// The start screen's parts go into the paper as the search sheet comes and are pressed up out of it
/// as the sheet leaves (`EmptyTabView.takeImprint`, driven by `+SearchSheet`). A new tab's start
/// screen is made the same way in front of the person, and its sheet comes a moment later
/// (docs/decisions.md, "The start screen, pressed into the paper"). Private is no variant of it.
extension BrowserViewController {
    /// Opens the field of a tab that just came, its start screen made first where that is seen
    /// (`StartMaking`). The keyboard never waits.
    func openField(on door: StartMaking.Door) {
        // Another new tab while the last one's sheet still waits: tabs in a row don't.
        if isEditingAddress { bringSheetNow() }
        makeStartScreen(door)
        let opens = !isEditingAddress
        beginAddressEditing()
        // The fold has been felt, and is the only thing that is.
        if opens, modeFoldUI.fold != nil { tabsUI.start.sinksUnfelt() }
        // The field did not open (a surface covers the bar): the start screen is made all the same.
        if !isEditingAddress { makeStartScreenNow() }
    }

    /// The start screen that came through `door` is blank paper from here, to be made on the first
    /// frame that shows it. Nothing where it is simply there.
    func makeStartScreen(_ door: StartMaking.Door) {
        let start = tabsUI.start, now = CACurrentMediaTime()
        let canPlay = tabsUI.isLaunchDone && !start.isHidden && !isEditingAddress && privateLockUI.shield == nil
            && !UIAccessibility.isVoiceOverRunning && EmptyTabView.imprintPlays
        let making = StartMaking.decide(
            door, canPlay: canPlay, searchCoversIt: chromeOnTop, folds: modeFoldUI.fold != nil,
            sinceLast: tabsUI.lastStartMaking.map { now - $0 }
        )
        guard making != .plain else { return }
        if making != .restsThenSearch {
            guard start.takeImprint(blank: true) else { return }
            tabsUI.lastStartMaking = now
        }
        sheetUI.waitsForMaking = true
        guard making == .made else { return }
        // No sheet to pace it: the next turn, once this one's work is on screen.
        DispatchQueue.main.async { [weak self] in self?.makeStartScreenNow() }
    }

    /// The blank paper is on screen: the start screen is made from now, and the sheet's wait runs.
    func makeStartScreenNow() {
        guard sheetUI.waitsForMaking else { return }
        sheetUI.waitsForMaking = false
        let now = CACurrentMediaTime()
        // A page, the switcher, a sheet or the lock came over it first: nobody sees it made.
        guard !tabsUI.start.isHidden, !isShowingGallery, presentedViewController == nil, privateLockUI.shield == nil else {
            sheetUI.notBefore = nil
            return tabsUI.start.makeUnseen()
        }
        sheetUI.notBefore = isEditingAddress ? now + FixedChoices.newTabSheetDelay : nil
        tabsUI.start.make(at: now)
    }

    /// A new tab's sheet is still to come: a tap anywhere asks for it, though its views already stand
    /// where they will be.
    var sheetIsStillToCome: Bool {
        isEditingAddress && (sheetUI.waitsForMaking || (sheetUI.notBefore ?? 0) > CACurrentMediaTime())
    }

    /// A key, a paste, dictation or a tap: the sheet that waits for a new tab's start screen comes
    /// now. What was typed is in the field already; only the sheet waited. False when none waits.
    @discardableResult
    func bringSheetNow() -> Bool {
        let ui = sheetUI
        guard sheetIsStillToCome else { return false }
        ui.waitsForMaking = false
        ui.notBefore = nil
        startHeldSheet()
        return true
    }

    // MARK: Pictures

    /// Makes the relief's pictures at idle, for a start screen of either mode: a new tab of the
    /// other one is made of paper too. One copy laid out a turn, the pictures off the main thread.
    func prepareImprints() {
        guard EmptyTabView.imprintPlays, view.window != nil else { return }
        guard !launchUI.imprintsWait else { return launchUI.imprintsAsked = true }
        let shown = showsPrivateMode
        prepareImprint(private: shown)
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.prepareImprint(private: !shown) }
        }
    }

    private func prepareImprint(private isPrivate: Bool) {
        // Asked for before Plain left the screen: made again when it is back.
        guard EmptyTabView.imprintPlays, view.window?.windowScene?.activationState != .background else { return }
        #if DEBUG
        // For films and tests of a start screen the paper can't take.
        if ProcessInfo.processInfo.arguments.contains("-PlainNoReliefPictures") { return }
        #endif
        let profile = session.tabs.activeProfile
        // Everything the pictures show is in the card picture's key.
        let key = startPictureKey(private: isPrivate, profile: profile)
        guard tabsUI.imprintKeys[isPrivate] != key, let copy = restingStartCopy(private: isPrivate, profile: profile) else { return }
        tabsUI.imprintKeys[isPrivate] = key
        tabsUI.start.prepareImprint(from: copy)
    }

    /// The pictures go with a memory warning, and in the background where they lie in Plain's memory (a
    /// full disk, `StartReliefArt.onDisk`) or are still being made. They are made again at idle. The
    /// keyboard's own dictation counts as a key.
    func observeImprints() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropImprints() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.tabsUI.start.restImprints() else { return }
                self.tabsUI.imprintKeys = [:]
            }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleStartLookRefresh() }
        }
        center.addObserver(forName: UITextInputMode.currentInputModeDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pill.textField.textInputMode?.primaryLanguage == "dictation" else { return }
                self.bringSheetNow()
            }
        }
    }

    private func dropImprints() {
        tabsUI.imprintKeys = [:]
        tabsUI.start.dropImprints()
    }
}
#endif
