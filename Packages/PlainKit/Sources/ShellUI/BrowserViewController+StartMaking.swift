#if canImport(UIKit)
import BrowserCore
import DesignSystem
import TabGalleryUI
import UIKit

// MARK: - The start screen in the paper: a new tab's is made, search presses it in

/// The start screen's parts sink into the paper as the search sheet comes and rise as it leaves; a new tab's are made the
/// same way (docs/decisions.md, "The start screen, pressed into the paper").
extension BrowserViewController {
    /// The keyboard never waits for the start screen.
    func openField(on door: StartMaking.Door) {
        // Tabs opened in a row don't wait for each other's sheet.
        if isEditingAddress { bringSheetNow() }
        makeStartScreen(door)
        let opens = !isEditingAddress
        beginAddressEditing()
        // The ink is the only thing felt. The swipe was felt as its card armed.
        if opens, modeFillUI.ink != nil || door == .swipe { tabsUI.start.sinksUnfelt() }
        // The field did not open (a surface covers the bar).
        if !isEditingAddress { makeStartScreenNow() }
    }

    /// Blank paper from here, made on the first frame that shows it.
    func makeStartScreen(_ door: StartMaking.Door) {
        let start = tabsUI.start, now = CACurrentMediaTime()
        let canPlay = tabsUI.isLaunchDone && !start.isHidden && !isEditingAddress && privateLockUI.shield == nil
            && !UIAccessibility.isVoiceOverRunning && EmptyTabView.imprintPlays
        let making = StartMaking.decide(
            door, canPlay: canPlay, searchCoversIt: chromeOnTop, pours: modeFillUI.ink != nil,
            sinceLast: tabsUI.lastStartMaking.map { now - $0 }
        )
        guard making != .plain else { return }
        guard start.takeImprint(blank: true) else { return }
        tabsUI.lastStartMaking = now
        sheetUI.waitsForMaking = true
        guard making == .made else { return }
        // No sheet to pace it: once this turn's work is on screen.
        DispatchQueue.main.async { [weak self] in self?.makeStartScreenNow() }
    }

    func makeStartScreenNow() {
        guard sheetUI.waitsForMaking else { return }
        sheetUI.waitsForMaking = false
        let now = CACurrentMediaTime()
        // Something came over it first: nobody sees it made.
        guard !tabsUI.start.isHidden, !isShowingGallery, presentedViewController == nil, privateLockUI.shield == nil else {
            sheetUI.notBefore = nil
            return tabsUI.start.makeUnseen()
        }
        sheetUI.notBefore = isEditingAddress ? now + FixedChoices.newTabSheetDelay : nil
        tabsUI.start.make(at: now)
    }

    /// A tap anywhere asks for the sheet, though its views already stand where they will be.
    var sheetIsStillToCome: Bool {
        isEditingAddress && (sheetUI.waitsForMaking || (sheetUI.notBefore ?? 0) > CACurrentMediaTime())
    }

    /// A key, a paste, dictation or a tap: the waiting sheet comes now. False when none waits.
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

    /// At idle, for both modes. One copy laid out a turn, the pictures off the main thread.
    func prepareImprints() {
        guard EmptyTabView.imprintPlays, view.window != nil else { return }
        let shown = showsPrivateMode
        prepareImprint(private: shown)
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.prepareImprint(private: !shown) }
        }
    }

    private func prepareImprint(private isPrivate: Bool) {
        guard EmptyTabView.imprintPlays, view.window?.windowScene?.activationState != .background else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-PlainNoReliefPictures") { return }
        #endif
        let profile = session.tabs.activeProfile
        let key = startLookKey(private: isPrivate, profile: profile)
        guard tabsUI.imprintKeys[isPrivate] != key, let copy = restingStartCopy(private: isPrivate, profile: profile) else { return }
        tabsUI.imprintKeys[isPrivate] = key
        tabsUI.start.prepareImprint(from: copy)
    }

    /// The pictures go with a memory warning, and in the background unless they lie on disk (`StartReliefArt.onDisk`). They
    /// are made again at idle.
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
