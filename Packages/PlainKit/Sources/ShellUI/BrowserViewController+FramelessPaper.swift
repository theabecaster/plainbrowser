#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import UIKit
import WebEngine

/// The paper of the way in and back, made at a quiet moment before the push and kept while Plain is on screen
/// (docs/decisions.md, "Frameless: the frame opens"). One tile of 256 KB for the look in use, on top of the 5
/// to 6 MB of pipelines the first one makes, which stay.
struct FramelessPaperState {
    fileprivate(set) var watch: Task<Void, Never>?
    /// Not before then: memory was short.
    fileprivate var from: ContinuousClock.Instant?
}

extension BrowserViewController {
    func installFramelessPaper() {
        // The paper's own view: it reads its look from its own traits, which change after the controller's.
        let traits: [UITrait] = [UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]
        framelessUI.fold.registerForTraitChanges(traits) { [weak self] (_: UIView, _) in self?.keepFramelessPaper() }
        let center = NotificationCenter.default
        // The look, or whether anything folds at all. Some of these are posted off the main thread.
        for name in [
            UIAccessibility.reduceTransparencyStatusDidChangeNotification, UIAccessibility.reduceMotionStatusDidChangeNotification,
            .NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
        ] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.keepFramelessPaper() }
            }
        }
        center.addObserver(self, selector: #selector(framelessMemoryIsShort), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(framelessSceneWentBehind(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
    }

    /// Asks for the paper at the next quiet moment. Cheap once it is there.
    func keepFramelessPaper() {
        framelessUI.fold.dropOtherLook(private: isFramelessPaperPrivate)
        guard framelessUI.paper.watch == nil, wantsFramelessPaper else { return }
        framelessUI.paper.watch = Task { [weak self] in
            for _ in 0..<FixedChoices.framelessPaperLooks {
                guard !Task.isCancelled else { return }
                guard self?.makesFramelessPaperNow() == false else { break }
                try? await Task.sleep(for: .seconds(FixedChoices.framelessPaperLook))
            }
            if !Task.isCancelled { self?.framelessUI.paper.watch = nil }
        }
    }

    private func makesFramelessPaperNow() -> Bool {
        guard wantsFramelessPaper else { return true }
        guard framelessPaperMoment.isQuiet else { return false }
        #if DEBUG
        if framelessUI.fold.debugLeavesPaperToThePush() { return true }
        #endif
        framelessUI.fold.prepare(private: isFramelessPaperPrivate)
        return true
    }

    private var wantsFramelessPaper: Bool { lacksFramelessPaper && isFramelessNear }

    private var isFramelessPaperPrivate: Bool { currentTab?.isPrivate == true }

    /// Nothing folds under Reduce Motion, in Low Power Mode and on a hot phone. The private shield's leaving is
    /// waited for: nothing says when it is over.
    private var lacksFramelessPaper: Bool {
        framelessUI.fold.lacksPaper(private: isFramelessPaperPrivate) && (Motion.playsPaper || Motion.crossfadesAtOnce)
    }

    /// The bars may go here, or are gone, in a window that is in front. What else has to end first says so itself.
    private var isFramelessNear: Bool {
        guard view.window?.windowScene?.activationState == .foregroundActive else { return false }
        return framelessUI.isOn || chromeRest != .hidden && mayHideControls(evenIfBehind: true)
    }

    private var framelessPaperMoment: FramelessPaperMoment {
        let ui = framelessUI
        var moment = FramelessPaperMoment()
        moment.isLaunching = !tabsUI.isLaunchDone || launchUI.imprintsWait || !launchUI.keyboardHolds.isEmpty
        moment.isNear = isFramelessNear && !isUnderPresentation
        // A tab brought back from the last session has not begun to load at first.
        moment.waitsForPage = currentTab.map { $0.isLoading || $0.navigationCount == 0 } == true && !hasFramelessPageDrawn
        moment.isMoving = !MainThreadQuiet.isQuiet(afterTouch: .seconds(FixedChoices.framelessPaperRest)) || screenTouches.isDown
            || ui.showsMotion || isChromeSnapping || duo.isResizing || tabsUI.swipe.isActive || tabsUI.swipe.isSwitchingTabs
            || pageScrollView?.isMovedByReader == true || Motion.crossfadesAtOnce
        moment.isTyping = ui.isKeyboardUp || isInPageField || session.pool.isKeyboardMoving
        moment.isShortOfMemory = ui.paper.from.map { $0 > .now } ?? false
        return moment
    }

    @objc private func framelessMemoryIsShort() {
        dropFramelessPaper()
        framelessUI.paper.from = .now + .seconds(FixedChoices.framelessPaperAfterWarning)
        keepFramelessPaper()
    }

    @objc private func framelessSceneWentBehind(_ note: Notification) {
        guard note.object as? UIScene === view.window?.windowScene else { return }
        dropFramelessPaper()
    }

    private func dropFramelessPaper() {
        framelessUI.paper.watch?.cancel()
        framelessUI.paper.watch = nil
        framelessUI.fold.discard()
    }
}
#endif
