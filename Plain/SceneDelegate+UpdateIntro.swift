import BrowserCore
import FeatureUI
import Foundation
import ShellUI
import Storage
import UIKit

// Update intros in the app (docs/research/update-intro.md): this scene holds the attempt when its
// launch splash plays. The rules and the state machine are FeatureUI's (`UpdateIntroRules`,
// `UpdateIntroAttempt`); this places the window, holds the keyboard and gives focus back.
extension SceneDelegate: UpdateIntroHost {
    /// Before the first frame, from values in memory (§3.2): when an update intro might show, the
    /// browser takes a second keyboard hold, which stays until the attempt ends. Whatever the
    /// launch opens to: on the last tab the page waits behind the intro (owner, 2026-12-07).
    func beginUpdateIntroAttempt(browser: BrowserViewController, window: BrowserWindow) {
        guard let current = UpdateIntros.current else { return }
        let override = UpdateIntroOverride.from(ProcessInfo.processInfo.arguments)
        let defaults = TestIsolation.defaults
        let might = UpdateIntroRules.mightShow(
            current: current, override: override, introSeen: defaults.bool(forKey: IntroGate.seenKey),
            seen: UpdateIntroGate.isSeen(current, defaults: defaults), onboardedThisLaunch: IntroGate.wasSeenThisLaunch,
            instanceMightShow: current.eligibility.mightShow(),
            launchedForCommand: !pendingCommands.isEmpty || pendingImportToken != nil || newWindowRequest != nil,
            hasSplash: true
        )
        guard might else { return }
        // An intro whose check answers "not needed" hands the launch to the next one (§3.3).
        let followers = UpdateIntroRules.followers(
            of: current, declared: UpdateIntros.declared, override: override,
            isSeen: { UpdateIntroGate.isSeen($0, defaults: defaults) }, instanceMightShow: { $0.eligibility.mightShow() }
        )
        guard UpdateIntroAttempt.shared.begin(current, followers: followers, override: override, host: self) else { return }
        browser.holdLaunchKeyboard(.updateIntro)
        // The check starts now, off the main thread, so its answer is in by the splash's end even
        // on the slow first launch after an update (owner bug, build 2612191358). Packages' reads
        // the database the launch already opens: one row, never a second opening.
        wirePackagesProbe()
        UpdateIntroAttempt.shared.startCheck()
        // What a touch or a key during the splash started decides whether it still shows (§3.1).
        window.watchesLaunchInput = true
    }

    /// The launch splash ended. The attempt hears of it once the scene is active (a missed
    /// splash ends before it is) and, when a touch reached the app during the splash's fade,
    /// once every finger is up and what the touch started has had a moment to show (§3.1).
    func updateIntroSplashEnded(_ ending: String) {
        guard UpdateIntroAttempt.shared.phase == .pending else { return }
        guard ending != "left" else { return UpdateIntroAttempt.shared.splashEnded(ending) }
        guard window?.windowScene?.activationState == .foregroundActive else {
            updateIntroEndingWaitsForActive = ending
            return
        }
        guard let browserWindow = window as? BrowserWindow, browserWindow.hasBeenTouched else {
            return UpdateIntroAttempt.shared.splashEnded(ending)
        }
        browserWindow.whenTouchesLift {
            Task { @MainActor in
                try? await Task.sleep(for: FixedChoices.updateIntroTouchSettle)
                UpdateIntroAttempt.shared.splashEnded(ending)
            }
        }
    }

    func updateIntroSceneBecameActive() {
        if updateIntroReturning {
            updateIntroReturning = false
            resumeUpdateIntroAttempt()
        }
        guard let ending = updateIntroEndingWaitsForActive else { return }
        updateIntroEndingWaitsForActive = nil
        updateIntroSplashEnded(ending)
    }

    /// Plain is back in front after the background, with no update intro shown in this process:
    /// one whose launch attempt was cut short (or a launch for a link, which has none) tries
    /// again now, by the same rules as a launch, instead of waiting for the next cold launch,
    /// which on a phone can be days away (owner bug, builds 2612191241 and 2612191358).
    private func resumeUpdateIntroAttempt() {
        guard browserShown, browser != nil, let current = UpdateIntros.current,
              window?.windowScene?.activationState == .foregroundActive else { return }
        let override = UpdateIntroOverride.from(ProcessInfo.processInfo.arguments)
        let defaults = TestIsolation.defaults
        let might = UpdateIntroRules.mightShow(
            current: current, override: override, introSeen: defaults.bool(forKey: IntroGate.seenKey),
            seen: UpdateIntroGate.isSeen(current, defaults: defaults), onboardedThisLaunch: IntroGate.wasSeenThisLaunch,
            instanceMightShow: current.eligibility.mightShow(),
            launchedForCommand: !pendingCommands.isEmpty || pendingImportToken != nil || newWindowRequest != nil,
            hasSplash: true
        )
        guard might else { return }
        let followers = UpdateIntroRules.followers(
            of: current, declared: UpdateIntros.declared, override: override,
            isSeen: { UpdateIntroGate.isSeen($0, defaults: defaults) }, instanceMightShow: { $0.eligibility.mightShow() }
        )
        wirePackagesProbe()
        guard UpdateIntroAttempt.shared.resume(current, followers: followers, override: override, host: self) else { return }
        // What the person does while the check runs decides whether it still shows.
        (window as? BrowserWindow)?.restartLaunchInputWatch()
    }

    /// Packages' check reads the database the launch already opens (packages-update-intro.md
    /// §1.2): one row, off the main thread, never a second opening.
    private func wirePackagesProbe() {
        let database = AppServices.shared.database
        PackagesUpdateEligibility.probe = .live(database: { await database.value })
    }

    /// The scene went to the background: its next return may try a cut-short intro again.
    func updateIntroSceneEnteredBackground() {
        updateIntroReturning = true
        UpdateIntroAttempt.shared.sceneEnteredBackground()
    }

    /// The scene left the foreground: a pending attempt waits for the next return to Plain.
    func updateIntroSceneLeft() {
        updateIntroEndingWaitsForActive = nil
        UpdateIntroAttempt.shared.sceneLeft(self)
    }

    /// After the first frame: the check starts off the main thread, and the newest intro this
    /// device has run is raised whatever happens next (§2.2).
    func updateIntroAfterFirstFrame() {
        guard let current = UpdateIntros.current else { return }
        UpdateIntroGate.raiseNewest(to: current)
        // Started with the attempt; this only covers an attempt begun without one.
        UpdateIntroAttempt.shared.startCheck()
    }

    // MARK: UpdateIntroHost

    func updateIntroBlocker() -> String? {
        guard window?.windowScene?.activationState == .foregroundActive else { return "inactive" }
        // Never on a launch where onboarding showed (a new user): onboarding marks every declared
        // intro, and this keeps it so even if an attempt began in another scene first.
        if IntroGate.wasSeenThisLaunch { return "onboarded" }
        // A return to Plain: the launch's input watch is long over. Anything over the browser,
        // or words being typed, waits for the next return.
        if UpdateIntroAttempt.shared.isResuming {
            if let browserWindow = window as? BrowserWindow {
                if browserWindow.hasBeenPressed { return "keys" }
                if browserWindow.fingersDown { return "touching" }
                if browserWindow.hasBeenTouched { return "busy" }
            }
            guard let browser, browser.isCalmForUpdateIntro, pendingCommands.isEmpty, pendingImportToken == nil,
                  newWindowRequest == nil else { return "busy" }
            return nil
        }
        // A key reached the app (a key command, or typing), or a finger is still down: the person
        // is at work. A touch that lifted counts only for what it started (`busy`).
        if let browserWindow = window as? BrowserWindow {
            if browserWindow.hasBeenPressed { return "keys" }
            if browserWindow.isTouching || browserWindow.fingersDown { return "touching" }
        }
        guard let browser, browser.isOnUntouchedLaunchScreen, pendingCommands.isEmpty, pendingImportToken == nil,
              newWindowRequest == nil else { return "busy" }
        return nil
    }

    func claimUpdateIntroTipSlot() -> Bool {
        browser?.claimLaunchTipSlot() ?? false
    }

    var updateIntroSearchUnchanged: Bool {
        browser?.isInUntouchedLaunchSearch ?? false
    }

    func releaseUpdateIntroHold(reload: Bool) {
        // A late check gives the keyboard back while the attempt waits on: the watch goes on.
        if UpdateIntroAttempt.shared.phase != .pending { (window as? BrowserWindow)?.watchesLaunchInput = false }
        browser?.releaseLaunchKeyboard(.updateIntro, reload: reload)
    }

    func presentUpdateIntro(_ intro: UpdateIntro, slides: [UpdateIntroSlide], generation: Int) {
        (window as? BrowserWindow)?.watchesLaunchInput = false
        // The keyboard draws above every window: after a late check or on a return to Plain it
        // is up, and goes down under the intro (a launch held it down from the first frame).
        if !UpdateIntroAttempt.shared.holdsKeyboard { browser?.holdKeyboardForLateUpdateIntro() }
        guard let windowScene = window?.windowScene else { return }
        let controller = IntroViewController(update: intro, slides: UpdateIntros.presentedSlides(slides))
        controller.messagesEngine = messagesEngine
        controller.onUpdateExit = { reason in UpdateIntroAttempt.shared.close(reason, generation: generation) }
        let introWindow = UIWindow(windowScene: windowScene)
        introWindow.windowLevel = .normal + 1
        AppAppearance.prepare(introWindow)
        introWindow.rootViewController = controller
        introWindow.makeKeyAndVisible()
        TestIsolationMarker.install(in: introWindow)
        updateIntroWindow = introWindow
        updateIntroController = controller
        let sceneID = ObjectIdentifier(windowScene)
        if let previous = updateIntroCoveredScene, previous != sceneID {
            BrowserViewController.setSceneCover(.updateIntro, in: previous, covered: false)
        }
        updateIntroCoveredScene = sceneID
        BrowserViewController.setSceneCover(.updateIntro, in: sceneID, covered: true)
        // Its music (and the ending's ring) is this scene's to cut if the scene goes.
        showedUpdateIntro = true
    }

    func dismissUpdateIntro(_ reason: UpdateIntroCloseReason, restoreFocus: Bool, generation: Int) {
        guard let introWindow = updateIntroWindow, let controller = updateIntroController else {
            releaseUpdateIntroHold(reload: false)
            UpdateIntroAttempt.shared.closed(generation: generation)
            return
        }
        if reason.isAbrupt {
            // A link's page is the change: gone at once, and the keyboard stays down for it.
            controller.cutForCommand()
            removeUpdateIntroWindow(introWindow)
            window?.makeKey()
            releaseUpdateIntroHold(reload: false)
            UpdateIntroAttempt.shared.closed(generation: generation)
            return
        }
        // Focus first, at the dissolve's start, so the keyboard rises under it.
        window?.makeKey()
        if restoreFocus { browser?.restoreLaunchSearchFocus() }
        // A field still focused (typing reached it, say) gets its keyboard back either way.
        releaseUpdateIntroHold(reload: true)
        controller.dissolve { [weak self] in
            self?.removeUpdateIntroWindow(introWindow)
            UpdateIntroAttempt.shared.closed(generation: generation)
        }
    }

    private func removeUpdateIntroWindow(_ introWindow: UIWindow) {
        introWindow.isHidden = true
        guard updateIntroWindow === introWindow else { return }
        updateIntroWindow = nil
        updateIntroController = nil
        if let sceneID = updateIntroCoveredScene {
            updateIntroCoveredScene = nil
            BrowserViewController.setSceneCover(.updateIntro, in: sceneID, covered: false)
        }
    }

    // MARK: Replay (Plain Dev and Debug)

    /// Settings > About's "Show Update Intro": the window in front closes its sheets and shows
    /// the update intro due next, or the newest, now.
    func observeUpdateIntroReplay(in windowScene: UIWindowScene) {
        guard UpdateIntroReplay.isAvailable, replayObserver == nil else { return }
        replayObserver = NotificationCenter.default.addObserver(
            forName: UpdateIntroReplay.requested, object: nil, queue: .main
        ) { [weak self, weak windowScene] _ in
            MainActor.assumeIsolated {
                guard let self, let windowScene, windowScene.activationState == .foregroundActive,
                      let current = UpdateIntroReplay.intro, let browser = self.browser else { return }
                // The keyboard draws above every window: a focused field gives it up first.
                let show = {
                    browser.view.window?.endEditing(true)
                    UpdateIntroAttempt.shared.replay(current, host: self)
                }
                if let sheet = browser.presentedViewController {
                    sheet.dismiss(animated: true) { show() }
                } else {
                    show()
                }
            }
        }
    }
}
