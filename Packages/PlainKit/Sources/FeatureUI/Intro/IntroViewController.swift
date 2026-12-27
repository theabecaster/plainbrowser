#if os(iOS)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import Soundtrack
import SwiftUI
import UIKit

/// The first-run intro: the Stem mark assembles on paper and the dawn opens behind it, then the steps (promise, what's
/// inside, icon where it can change,
/// blocking demo, Browse for Me where Apple Intelligence can run), then the setup pages: the
/// default browser when its prompts are on, and the account. Skip goes to the setup. The end
/// dissolves it into the search field. See docs/research/intro.md.
///
/// Shown once (`IntroGate`). The app puts it in its own window above the browser's: on finish it
/// calls `onFinish`, the app brings up the browser (its search field takes focus, the keyboard
/// rises), and then calls `dissolve(completion:)` to fade the intro off the top.
public final class IntroViewController: UIViewController {
    /// Runs once, when the user finishes or skips. The intro is already marked seen.
    public var onFinish: (() -> Void)?
    /// An update intro's end: once, after the step lifted away, with how it was left. The app
    /// closes the attempt with it (`UpdateIntroAttempt.close`), which dissolves the window.
    public var onUpdateExit: ((UpdateIntroCloseReason) -> Void)?
    /// The Messages engine the Messages step signs in with (the app wires it). Nil: the step
    /// says Messages can't be reached.
    public var messagesEngine: IntroMessagesEngine?

    /// Read by the tests.
    let model: IntroModel
    private let dawn = DawnView()
    private let mark = StemMarkView(shadowed: true)
    private lazy var steps = UIHostingController(rootView: IntroStepsView(model: model))
    private enum MarkPlace { case launch, splash, promise, gone }
    private var markPlace = MarkPlace.splash
    private var splashInterval: OSSignpostIntervalState?
    /// The bounds, safe area and mode the dawn was last laid out for.
    private var laidOut: (CGRect, CGRect, IntroLayout.Mode)?
    private var didStart = false
    /// The window's hierarchy reports a hinge (`UIHingeInteraction`): the phone folds.
    private var hasHinge = false
    private var isSplashing = false
    private let splashTap = UITapGestureRecognizer()
    /// Reads the on-device model's availability (ShellUI's `OnDeviceAI` in the app).
    private let aiAvailability: @MainActor () async -> AIAvailability
    private var firstAnswer: Task<Void, Never>?
    private var aiCheck: Task<Void, Never>?
    private var foregroundObserver: (any NSObjectProtocol)?
    private var defaultBrowserObserver: (any NSObjectProtocol)?
    private var activationObserver: (any NSObjectProtocol)?
    /// The intro's music, heard and felt (docs/research/intro-sound.md, intro-haptics.md). It
    /// follows the steps; nothing here waits for it. Released without an end (the scene going
    /// away), it is cut.
    private var music: IntroMusicRun?

    /// - Parameter aiAvailability: the model's availability, read once before the first step
    ///   (it decides whether the Browse for Me step shows) and again while that step needs it.
    public init(aiAvailability: @escaping @MainActor () async -> AIAvailability = { .deviceNotEligible }) {
        self.aiAvailability = aiAvailability
        model = IntroModel(
            defaultBrowserStep: DefaultBrowserPrompts.offersIntroStep(),
            iconStep: AppIcons.isSupported,
            icon: AppIcons.current,
            resumeStep: TestIsolation.defaults.string(forKey: IntroGate.resumeStepKey).flatMap(IntroModel.Step.init),
            rehearsesDefault: WebBrowserEntitlement.isRehearsal && !TestIsolation.isActive
        )
        super.init(nibName: nil, bundle: nil)
    }

    /// An update intro (docs/research/update-intro.md §4.1): the intro's paper, dawn, steps and
    /// motion, with no splash mark, model check, icon previews or default-browser refresh. The
    /// dawn is at the first slide's scene from the first frame.
    public init(update intro: UpdateIntro, slides: [UpdateIntroSlide]? = nil) {
        aiAvailability = { .deviceNotEligible }
        model = IntroModel(update: intro, slides: (slides ?? intro.slides).map(\.step), icon: AppIcons.current,
                           rehearsesDefault: WebBrowserEntitlement.isRehearsal && !TestIsolation.isActive)
        super.init(nibName: nil, bundle: nil)
    }

    private var isUpdate: Bool { model.isUpdate }

    isolated deinit {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        if let defaultBrowserObserver { NotificationCenter.default.removeObserver(defaultBrowserObserver) }
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        firstAnswer?.cancel()
        aiCheck?.cancel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func viewDidLoad() {
        super.viewDidLoad()
        // The paper is the launch screen's color, so the launch hands over without a change.
        view.backgroundColor = Palette.background
        view.accessibilityIdentifier = "intro"
        // UIKit's own answer to "does this phone fold": a hinge interaction gets a hinge only in a
        // hierarchy that has one (nil elsewhere). It only reads; nothing here follows the angle.
        view.addInteraction(UIHingeInteraction { [weak self] _, update in
            guard let self else { return }
            self.hasHinge = update.hinge != nil
            // Folding partway or flat again moves the columns onto or off the crease
            // (`reservedRegions(kind: .division)`, read in the layout pass).
            self.view.setNeedsLayout()
        })
        let ground = IntroPaper.makeGround()
        ground.frame = view.bounds
        ground.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(ground)
        dawn.frame = view.bounds
        dawn.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(dawn)

        addChild(steps)
        steps.view.backgroundColor = .clear
        steps.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(steps.view)
        // The steps end at the keyboard's top, and SwiftUI makes no second room for it: left to
        // SwiftUI, the Messages step's scroll view was both shortened for the keyboard and inset
        // by its whole height, so the sign-in thought 104 pt were left over the number pad on the
        // iPhone SE and left Not Now half under the keys (final batch, 2026-12-06). No other step
        // has a field. A floating keyboard (iPad's number pad) moves nothing.
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            steps.view.topAnchor.constraint(equalTo: view.topAnchor),
            steps.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            steps.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            steps.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        steps.safeAreaRegions = .container
        steps.didMove(toParent: self)

        mark.accessibilityIdentifier = "introMark"
        // The mark wears the Home Screen icon's colors, as the splash before it did.
        mark.apply(SplashTheme.theme(for: splashIcon ?? model.icon))
        view.addSubview(mark)

        if isUpdate {
            model.onStepChange = { [weak self] step in self?.stepChanged(to: step) }
            model.onTypingChange = { [weak self] in self?.typingChanged() }
            model.onFinish = { [weak self] completed in self?.finished(completed: completed) }
            mark.isHidden = true
            markPlace = .gone
            if model.steps.contains(.defaultBrowser) { watchDefaultBrowser() }
            return
        }
        // Only for the splash; it never takes a touch from the steps' buttons.
        splashTap.addTarget(self, action: #selector(splashTapped))
        splashTap.cancelsTouchesInView = false
        view.addGestureRecognizer(splashTap)
        model.onStepChange = { [weak self] step in self?.stepChanged(to: step) }
        model.onTypingChange = { [weak self] in self?.typingChanged() }
        model.onFinish = { [weak self] completed in self?.finished(completed: completed) }
        // Icon previews decode off the main thread now, so the icon step has them when it comes.
        Task { [model] in await model.loadPreviews() }
        // The model's answer comes in during the splash, so the steps are known before the first.
        firstAnswer = Task { [weak self, aiAvailability] in
            let answer = await aiAvailability()
            self?.model.setAIAvailability(answer)
        }
        // Back from Settings (Apple Intelligence turned on, or not): read the answer again.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAI() }
        }
        watchDefaultBrowser()
    }

    /// The default page's answers: the system's to the read after the splash or to another window
    /// (Plain already is the default: the page leaves the intro, or says so if it is up), and the
    /// one to a trip to Settings, when this window's scene is active again. Not when the app comes to
    /// the foreground: an iPad can keep Plain in sight beside Settings.
    private func watchDefaultBrowser() {
        defaultBrowserObserver = NotificationCenter.default.addObserver(
            forName: DefaultBrowserPrompts.changed, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, DefaultBrowserStatus.cached() == true else { return }
                self.model.dropDefaultBrowserStep()
                self.model.defaultFoundProven()
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let scene = (notification.object as? UIScene).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let own = self.view.window?.windowScene, ObjectIdentifier(own) == scene else { return }
                self.returnedFromSettings()
            }
        }
    }

    private func returnedFromSettings() {
        guard model.defaultPage == .away, let trip = model.defaultTrip else { return }
        let interval = Signposts.signposter.beginInterval(Signposts.introDefaultAnswer)
        Task { [weak self] in
            let answer = await DefaultBrowserPrompts.answer(to: trip)
            self?.model.returnedFromSettings(answer, trip: trip)
            Signposts.signposter.endInterval(Signposts.introDefaultAnswer, interval, "\(String(describing: answer), privacy: .public)")
        }
    }

    /// An iPad window's controls sit in its top-leading corner, inside the plain safe area: the
    /// safe area's top moves past them (`WindowControls.topInset`), so the dawn window and the
    /// SwiftUI steps (the rings and Skip) start under them. 0 on phones, the Duo and a full-screen
    /// iPad.
    private func clearWindowControls() {
        let current = additionalSafeAreaInsets.top
        let extra = WindowControls.topInset(in: view, limit: CGFloat(FixedChoices.windowControlsInsetLimit))
        guard abs(extra - current) > 0.5 else { return }
        additionalSafeAreaInsets.top = extra
    }

    /// The safe area the steps are laid out in: clear of an iPad window's controls
    /// (`clearWindowControls`), the plain safe area everywhere else.
    private var contentFrame: CGRect {
        view.safeAreaLayoutGuide.layoutFrame
    }

    /// Where the dawn and the mark are placed: the page the steps are on (`IntroLayout.spread`).
    private var stage: CGRect {
        IntroLayout.spread(safe: contentFrame, bounds: view.bounds, mode: model.mode)
    }

    /// UIKit re-runs this when the reserved regions change (the fold): lay out again for them.
    override public func updateViewConstraints() {
        super.updateViewConstraints()
        view.setNeedsLayout()
    }

    /// The layout for the window now (`IntroLayout.Mode`): from the size classes, the safe area, the
    /// text size and the fold's region. Never the device, the screen or the orientation.
    private func mode(safe: CGRect) -> (mode: IntroLayout.Mode, rowInset: CGFloat) {
        let traits = traitCollection
        let widthRegular = traits.horizontalSizeClass == .regular
        let heightRegular = traits.verticalSizeClass == .regular
        guard widthRegular, heightRegular else { return (.phone, 0) }
        let division = view.reservedRegions(kind: .division, options: .includeInactive).first
        // A vertical crease only (book pose); a horizontal one (tabletop) needs no layout of its own.
        let fold = division.map(\.frame).flatMap { $0.height > $0.width ? Double($0.minX)...Double($0.maxX) : nil }
        guard let columns = IntroRules.columns(
            safe: Double(safe.minX)...Double(safe.maxX), widthRegular: widthRegular, heightRegular: heightRegular,
            accessibilityText: traits.preferredContentSizeCategory.isAccessibilityCategory,
            safeHeight: Double(safe.height), fold: fold, foldActive: division?.isActive ?? false
        ) else { return (.regular, 0) }
        // The spread keeps the phone's side margin from the safe edges (more where it is centered).
        let margin = CGFloat(FixedChoices.introWideMargin)
        let leftLower = CGFloat(columns.words.lowerBound)
        let rightUpper = CGFloat(columns.picture.upperBound)
        let left = max(leftLower, safe.minX + margin)...CGFloat(columns.words.upperBound)
        let right = CGFloat(columns.picture.lowerBound)...min(rightUpper, safe.maxX - margin)
        // The art leads, the words and buttons follow (art, headline, line, buttons): the art on
        // the right in a right-to-left language.
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        // There the art is under the clock and keeps clear of it whole.
        guard !rightToLeft else { return (.wide(words: left, picture: right), 0) }
        let words = IntroLayout.words(right, bounds: view.bounds, hasFold: fold != nil)
        return (.wide(words: words.span, picture: left), words.rowInset)
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        clearWindowControls()
        let safe = contentFrame
        if model.safeHeight != safe.height { model.safeHeight = safe.height }
        if model.safeMinX != safe.minX { model.safeMinX = safe.minX }
        let (mode, rowInset) = self.mode(safe: safe)
        if model.wordsRowInset != rowInset { model.wordsRowInset = rowInset }
        let spread = IntroLayout.spread(safe: safe, bounds: view.bounds, mode: mode)
        if model.spreadTop != spread.minY - safe.minY { model.spreadTop = spread.minY - safe.minY }
        if model.spreadHeight != spread.height { model.spreadHeight = spread.height }
        if model.mode != mode {
            let changed = laidOut != nil
            model.mode = mode
            if changed, let step = model.step {
                // The step's parts are rebuilt in the new arrangement: they show at once, and
                // VoiceOver finds its place again in it. The regular layouts put it on the
                // headline themselves (`IntroWideSteps`); the phone's (folded shut) starts the
                // step over for it, as a step change does, once the rebuilt step is on screen.
                model.modeChangedOnStep = step
                if mode == .phone, UIAccessibility.isVoiceOverRunning {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        UIAccessibility.post(notification: .screenChanged, argument: nil)
                    }
                }
            }
        }
        // A fold or unfold changes the traits and the bounds together, so this pass sees it.
        let traits = traitCollection
        let canUnfold = IntroRules.showsUnfoldRow(
            isPhone: traits.userInterfaceIdiom == .phone, hasHinge: hasHinge, hasVerticalBarEdge: traits.verticalBarEdge != .unspecified,
            widthRegular: traits.horizontalSizeClass == .regular, heightRegular: traits.verticalSizeClass == .regular
        )
        if model.canUnfold != canUnfold { model.canUnfold = canUnfold }
        fitSheet()
        layoutMark()
        // A new size (the Duo unfolding, a rotation) moves the dawn with it, at once.
        if laidOut.map({ $0.0 != view.bounds || $0.1 != safe || $0.2 != mode }) ?? true {
            laidOut = (view.bounds, safe, mode)
            if let step = model.step { dawn.apply(scene(step)) }
        }
    }

    /// The first frame is the launch color alone: no mark yet, no dawn.
    override public func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard !didStart else { return }
        mark.isHidden = true
        dawn.alpha = 0
        // An update intro's paper comes in over the browser (`arrive`).
        if isUpdate { view.alpha = 0 }
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        if isUpdate {
            arrive()
            return
        }
        // The splash's clock starts at the vsync after the first frame reached the render server,
        // not when the view appears: the first frame of a cold launch can take a few hundred ms,
        // and the mark would otherwise show up already half drawn.
        let link = CADisplayLink(target: self, selector: #selector(firstFrameDidCommit(_:)))
        link.add(to: .main, forMode: .common)
    }

    @objc private func firstFrameDidCommit(_ link: CADisplayLink) {
        link.invalidate()
        firstFrameCommitted = true
        // The first frame is out: the music's files open now, off the main thread, and whether
        // this phone can play the haptic music is known before the first step.
        IntroMusic.prepare()
        if !waitsForLaunchSplash { playSplash() }
    }

    /// The launch splash covers the intro's first frame (docs/state-rules.md, "Launch splash"):
    /// the mark waits to assemble until the dive opens onto it. Set before the view appears.
    public var waitsForLaunchSplash = false
    private(set) var firstFrameCommitted = false

    /// The launch splash is opening (or gone): the mark assembles now.
    public func launchSplashIsOpening() {
        guard waitsForLaunchSplash else { return }
        waitsForLaunchSplash = false
        if sheet != nil { return openSheet() }
        if firstFrameCommitted, !isSplashing, mark.isHidden { playSplash() }
    }

    /// Debug builds: the icon the splash was asked to wear.
    private let splashIcon = SplashDebug(arguments: ProcessInfo.processInfo.arguments).icon

    /// The splash's paper, over the intro's, until it has opened.
    private var sheet: IntroSheetView?

    /// The splash's mark is this one from now on: the same picture at the same place, under the splash.
    /// False: this window is not the one the splash was laid out for.
    func takeMark(_ handover: SplashHandover) -> Bool {
        guard sheet == nil, waitsForLaunchSplash, firstFrameCommitted, !isSplashing, view.bounds.size == handover.layout.size else { return false }
        let sheet = IntroSheetView(handover)
        view.insertSubview(sheet, belowSubview: dawn)
        self.sheet = sheet
        clockOnSheet = true
        setNeedsStatusBarAppearanceUpdate()
        markPlace = .launch
        mark.showAssembled()
        mark.wear(handover)
        mark.isHidden = false
        layoutMark()
        return true
    }

    /// The icon's paper opens from under the ring, and out of the mark the dawn opens while the mark goes
    /// straight to its place on the first page.
    private func openSheet() {
        isSplashing = true
        splashInterval = Signposts.signposter.beginAnimationInterval(Signposts.introSplash)
        music = IntroMusic.begin(.splash)
        if Motion.prefersCrossfade {
            // Only the paper under the mark changes.
            clockLeavesSheet()
            mark.shed(duration: Motion.crossfadeDuration)
            sheet?.fade { [weak self] in
                guard let self else { return }
                dropSheet()
                // Held: only a tap ends the splash (`holdsSplash`).
                if !Self.holdsSplash { splashEnded() }
            }
            return
        }
        after(FixedChoices.introSheetOpening * (sheet?.clearsTop ?? 0)) { $0.clockLeavesSheet() }
        sheet?.open { [weak self] in self?.dropSheet() }
        mark.shed(duration: FixedChoices.introMarkChange)
        after(FixedChoices.introSheetLead) {
            // Held: only a tap ends the splash (`holdsSplash`).
            if !Self.holdsSplash { $0.splashEnded() }
        }
    }

    private func clockLeavesSheet() {
        guard clockOnSheet else { return }
        clockOnSheet = false
        UIView.animate(withDuration: 0.15) { self.setNeedsStatusBarAppearanceUpdate() }
    }

    private func dropSheet() {
        sheet?.removeFromSuperview()
        sheet = nil
        clockLeavesSheet()
    }

    /// The window changed (the Duo folded or turned) while the splash's paper still lay over the intro:
    /// it was cut for the old one, so it goes at once and the mark takes its place in the new one.
    private func fitSheet() {
        guard let sheet, sheet.layout.size != view.bounds.size else { return }
        dropSheet()
        mark.shed(duration: 0)
        guard markPlace == .launch else { return }
        markPlace = .splash
        // Not opening yet: the splash ends with the change too, and the mark is written as without one.
        if waitsForLaunchSplash { mark.isHidden = true }
    }

    private func after(_ seconds: Double, _ body: @escaping (IntroViewController) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self.map(body) }
    }

    /// The clock is on the splash's paper until that has opened past it.
    private var clockOnSheet = false
    override public var preferredStatusBarStyle: UIStatusBarStyle {
        guard clockOnSheet, let sheet else { return .default }
        return sheet.statusBarIsLight ? .lightContent : .darkContent
    }

    // MARK: Splash

    private func playSplash() {
        isSplashing = true
        splashInterval = Signposts.signposter.beginAnimationInterval(Signposts.introSplash)
        // One guitar fades in as the mark assembles. The splash never waits for it.
        music = IntroMusic.begin(.splash)
        mark.isHidden = false
        mark.assemble(onLanded: { Haptic.tap.play() }, completion: { [weak self] in
            // Held: only a tap ends the splash (`holdsSplash`).
            guard let self, !Self.holdsSplash else { return }
            splashEnded()
        })
    }

    /// `-PlainIntroSplashHold`, Debug builds: the intro's own splash waits for a tap instead of
    /// ending when the mark has assembled, so a UI test can tell the tap's work from the clock's.
    private static let holdsSplash: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-PlainIntroSplashHold")
        #else
        false
        #endif
    }()

    /// A tap during the splash lands the mark at once and goes on.
    @objc private func splashTapped() {
        guard isSplashing else { return }
        // The splash's mark is whole already: only one still being written is finished here.
        if markPlace == .splash { mark.showAssembled() }
        splashEnded()
    }

    private func splashEnded() {
        guard isSplashing else { return }
        isSplashing = false
        view.removeGestureRecognizer(splashTap)
        if let splashInterval { Signposts.signposter.endInterval(Signposts.introSplash, splashInterval) }
        splashInterval = nil
        // Is Plain the default browser already (picked before its first launch)? Asked off the
        // main thread, out of the launch; the answer is in long before the last step.
        // Not when Plain was killed during a trip to Settings: that page asks, and says the answer.
        if model.steps.contains(.defaultBrowser), !(model.resumes && DefaultBrowserStatus.pendingTrip() != nil) {
            Task { await DefaultBrowserPrompts.refreshStatusIfDue() }
        }
        // The first step waits a moment at most for the model's answer; without it the intro goes
        // on with no Browse for Me step. The answer is almost always in by now.
        guard !model.resumes, model.aiAvailability == nil, let firstAnswer else {
            model.start()
            return
        }
        // Two independent tasks, whichever ends first starts the intro (`start` runs once): a task
        // group would wait for the answer even after the timeout.
        Task { [weak self] in
            await firstAnswer.value
            self?.model.start()
        }
        Task { [weak self] in
            try? await Task.sleep(for: IntroMotion.aiAnswerWait)
            self?.model.start()
        }
    }

    // MARK: Apple Intelligence

    /// Reads the answer again while the Browse for Me step is on screen (on arriving, and back
    /// from Settings), and every few seconds while the model is getting ready.
    private func checkAI() {
        // Only on its own step: the other steps never read it.
        guard model.step == .browseForMe else { return }
        aiCheck?.cancel()
        aiCheck = Task { [weak self, aiAvailability] in
            while !Task.isCancelled {
                let answer = await aiAvailability()
                guard let self, !Task.isCancelled else { return }
                Signposts.signposter.emitEvent(Signposts.introAIAvailability, "\(String(describing: answer), privacy: .public)")
                model.setAIAvailability(answer)
                guard model.step == .browseForMe, model.browseForMe == .gettingReady else { return }
                try? await Task.sleep(for: IntroMotion.aiRecheck)
            }
        }
    }

    // MARK: Steps

    private func scene(_ step: IntroModel.Step) -> DawnView.Scene {
        IntroLayout.scene(step, safe: stage, mode: model.mode, trailingControls: trailingControls, typing: model.typingOnPhone)
    }

    /// The room the music's glyph and Skip take at the dawn window's right edge, so a band's
    /// sun rises beside them, not under them. Kept while the glyph is hidden too: it comes back with
    /// no new layout. 0 with no music (the sun was always clear of Skip alone) and in a right-to-left layout (they are on the left).
    private var trailingControls: CGFloat {
        // On wide screens they are on the paper over the words, not in the window.
        guard Soundtrack.shared.hasMusic, !model.mode.isWide, view.effectiveUserInterfaceLayoutDirection == .leftToRight else { return 0 }
        // Skip's inset and width (which grows with the text size), then the glyph's target. An
        // update intro's last slide has no Skip: the inset alone.
        // The words' width at the default size: "Not Now", or "Skip" (`StepView.skipButton`).
        let words: CGFloat = model.showsTopNotNow ? 66 : 33
        let skip = model.showsSkip || model.showsTopNotNow ? max(44, UIFontMetrics(forTextStyle: .body).scaledValue(for: words) + 2 * IntroLayout.controlPadding) : 0
        let glyph = max(44, UIFontMetrics(forTextStyle: .body).scaledValue(for: 22) + 2 * IntroLayout.controlPadding)
        return IntroLayout.rowInset + skip + glyph
    }

    /// A Messages field opened or closed on the phone's layout: the window closes to a band for the
    /// keyboard, or opens again, on the curve the page moves on.
    private func typingChanged() {
        guard let step = model.step, dawn.scene != nil else { return }
        dawn.apply(scene(step), animation: Motion.prefersCrossfade ? IntroMotion.crossfade : Motion.reveal)
    }

    private func stepChanged(to step: IntroModel.Step?) {
        if dawn.scene == nil, let step {
            openDawn(on: step)
        } else if let step {
            dawn.apply(scene(step), animation: IntroMotion.dawnStep)
        }
        // A pick on the icon step recolors the mark for a return to the promise step.
        mark.apply(SplashTheme.theme(for: splashIcon ?? model.icon))
        switch step {
        case .promise: moveMark(to: .promise)
        default: moveMark(to: .gone)
        }
        if let step {
            UIAccessibility.post(notification: .screenChanged, argument: nil)
            // The mix moves with the step; its figure lands inside the step's entrance.
            music?.move(to: cue(for: step))
        }
        // On the Browse for Me step the answer is read again (the model may have finished
        // downloading meanwhile); elsewhere no checks run.
        if step == .browseForMe { checkAI() } else { aiCheck?.cancel() }
        messagesSignIn(on: step)
        guard let step, !isUpdate else { return }
        if step.isSetup { TestIsolation.defaults.set(step.rawValue, forKey: IntroGate.resumeStepKey) }
        // Back after Plain was killed during the trip to Settings: this launch is the return.
        if step == .defaultBrowser { returnedFromSettings() }
        // The page before the default page: its route's icon, where no icon step decoded it.
        if let index = model.steps.firstIndex(of: step), model.steps.dropFirst(index + 1).first == .defaultBrowser {
            Task { [model] in await model.loadRouteIcon() }
        }
    }

    /// The signature moment: the dawn opens out of the mark's window and grows into the page's while the
    /// mark settles on its sill.
    private func openDawn(on step: IntroModel.Step) {
        let target = scene(step)
        guard !Motion.prefersCrossfade, let from = markRect(at: markPlace), let to = step == .promise ? markRect(at: .promise) : from else {
            dawn.apply(target)
            UIView.animate(withDuration: Motion.crossfadeDuration) { self.dawn.alpha = 1 }
            return
        }
        UIView.animate(withDuration: FixedChoices.introDawnFade) { self.dawn.alpha = 1 }
        dawn.open(DawnOpening(from: StemMarkView.ring(in: from), to: StemMarkView.ring(in: to), target: target))
    }

    private func moveMark(to place: MarkPlace) {
        guard place != markPlace else { return }
        markPlace = place
        if place == .gone {
            // It leaves with the step around it: the same fade and slight shrink (a fade alone
            // under Reduce Motion).
            let reduce = Motion.prefersCrossfade
            let shrunk = mark.transform.scaledBy(x: 0.92, y: 0.92)
            UIView.animate(withDuration: reduce ? Motion.crossfadeDuration : 0.32, delay: 0,
                           options: [.curveEaseIn, .allowUserInteraction]) {
                self.mark.alpha = 0
                if !reduce { self.mark.transform = shrunk }
            } completion: { _ in
                self.mark.isHidden = true
            }
            return
        }
        if Motion.prefersCrossfade, !mark.isHidden {
            // One mark at a time: it goes where it was, then comes at its place. A crossfade of the view showed
            // both. All of it runs in the render server: the page is being built just then.
            let layer = mark.layer, old = (layer.position, layer.transform)
            layoutMark()
            for (key, value) in [("position", NSValue(cgPoint: old.0)), ("transform", NSValue(caTransform3D: old.1))] {
                let stay = CABasicAnimation(keyPath: key)
                stay.fromValue = value
                stay.toValue = value
                stay.duration = Motion.crossfadeDuration / 2
                layer.add(stay, forKey: "stay " + key)
            }
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [1, 0, 1]
            fade.duration = Motion.crossfadeDuration
            layer.add(fade, forKey: "crossfade")
            return
        }
        // Onto the promise step's place, on the same spring as the dawn opening behind it.
        Motion.animate(IntroMotion.dawn, crossfading: view) {
            self.layoutMark()
        }
    }

    /// The mark's square at one of its places; nil where it has none.
    private func markRect(at place: MarkPlace) -> CGRect? {
        switch place {
        case .launch:
            // The icon's paper is gone, and the mark waits where that had it.
            guard let launch = sheet?.layout else { return mark.frame }
            let side = StemMarkView.side(unit: launch.unit)
            return CGRect(x: launch.markRect.midX - side / 2, y: launch.markRect.midY - side / 2, width: side, height: side)
        case .splash: return IntroLayout.splashMark(safe: stage, mode: model.mode)
        case .promise: return IntroLayout.promiseMark(safe: stage, mode: model.mode)
        case .gone: return nil
        }
    }

    private func layoutMark() {
        guard let target = markRect(at: markPlace) else { return }
        // Moved by center and scale, so the layers inside never relayout mid-flight.
        let base = CGRect(x: 0, y: 0, width: 220, height: 220)
        if mark.bounds != base { mark.bounds = base }
        mark.center = CGPoint(x: target.midX, y: target.midY)
        let scale = target.width / base.width
        mark.transform = CGAffineTransform(scaleX: scale, y: scale)
    }

    // MARK: Finish

    /// The scene each step plays: the band grows as the sun climbs. An update intro climbs the
    /// update ladder, whatever its slides (intro-sound.md §2, "Update intros").
    private func cue(for step: IntroModel.Step) -> SoundtrackCue {
        if isUpdate {
            return .update(slide: model.steps.firstIndex(of: step) ?? 0, of: model.steps.count)
        }
        return switch step {
        case .promise: .promise
        case .inside: .inside
        case .icon: .icon
        case .blocking: .blocking
        case .browseForMe: .browseForMe
        // The band is whole on the last page, whichever that is.
        case .messages, .defaultBrowser: model.isLastStep ? .defaultBrowser : .messages
        // Never in onboarding (an update intro's slide, which plays its rung above).
        case .packages, .frameless: .update(slide: 0, of: 1)
        }
    }

    private func finished(completed: Bool) {
        if isUpdate {
            updateFinished(completed: completed)
            return
        }
        // On the tap: a completion resolves (the ending chord lands as the dissolve runs and
        // rings out over the search field); Skip and Not Now fade. The ring-out
        // is the soundtrack's own, so it outlives this window.
        music?.end(completed ? .resolve : .fade)
        IntroGate.markSeen()
        // The new user met the current update intro's feature here, or chose to skip it.
        UpdateIntroGate.onboardingFinished()
        view.isUserInteractionEnabled = false
        moveMark(to: .gone)
        // The step's own dissolve runs first; the browser comes up as it ends.
        // Weak: an intro a command already took down is not kept for its finish (bug audit W15).
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Motion.prefersCrossfade ? 0.15 : 0.22))
            self?.onFinish?()
        }
    }

    // MARK: Update intros (docs/research/update-intro.md)

    /// The update intro comes in as the splash's window goes: the paper and the settled dawn
    /// fade in, then the slide's parts arrive. No zoom: the dive already carried the movement.
    private func arrive() {
        // Its only page left before it showed (Plain just turned out to be the default): over, unseen.
        guard let first = model.steps.first else { return model.finish(completed: false) }
        IntroMusic.prepare()
        view.layoutIfNeeded()
        dawn.apply(scene(first))
        dawn.alpha = 1
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.updateIntroShow)
        UIView.animate(withDuration: Motion.prefersCrossfade ? Motion.crossfadeDuration : 0.3, delay: 0, options: [.curveEaseOut]) {
            self.view.alpha = 1
        }
        model.start()
        music = IntroMusic.begin(cue(for: first))
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        Task {
            try? await Task.sleep(for: .seconds(IntroMotion.stepSettle))
            Signposts.signposter.endInterval(Signposts.updateIntroShow, interval)
        }
    }

    /// The update intro's exits: Done resolves (with its success), any other way out fades. The
    /// step lifts away first; the app then dissolves the window (`dissolve`).
    private func updateFinished(completed: Bool) {
        let reason = model.exitReason
        // Again at its end, which may be a day later.
        if model.steps.contains(.defaultBrowser) { IntroGate.noteDefaultPageShown() }
        music?.end(reason == .done ? .resolve : .fade)
        view.isUserInteractionEnabled = false
        presentedViewController?.dismiss(animated: true)
        Task {
            try? await Task.sleep(for: .seconds(Motion.prefersCrossfade ? 0.15 : 0.22))
            onUpdateExit?(reason)
        }
    }

    /// A link arrived (or the scene went): whatever the step had up goes at once, the music is
    /// cut, and nothing a slide started draws again. The app removes the window.
    public func cutForCommand() {
        model.cut()
        // The step's sign-in goes too: a code that is out waits for the next Passport.
        messagesSignIn(on: nil)
        music?.end(.cut)
        view.isUserInteractionEnabled = false
        presentedViewController?.dismiss(animated: false)
    }

    /// Escape acts in an update intro and on onboarding's setup pages; the tour is not left by it.
    private var escapes: Bool { isUpdate || model.step?.isSetup == true }

    /// The escape gesture (VoiceOver) and Esc: an update intro's Skip where it shows, else the
    /// page's own way out (Not Now on a setup page).
    override public func accessibilityPerformEscape() -> Bool {
        guard escapes else { return super.accessibilityPerformEscape() }
        model.escape()
        return true
    }

    override public var keyCommands: [UIKeyCommand]? {
        guard escapes else { return super.keyCommands }
        let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapePressed))
        escape.wantsPriorityOverSystemBehavior = true
        return [escape]
    }

    @objc private func escapePressed() {
        model.escape()
    }

    // MARK: Messages

    /// The Messages step's sign-in: Passport's flow, made as the step comes (the engine reads its
    /// session off the main thread) and let go as it leaves. A sign-in still out when the step
    /// is left keeps the session it makes; nothing of it draws here again.
    private func messagesSignIn(on step: IntroModel.Step?) {
        if step == .messages {
            guard model.messagesFlow == nil else { return }
            guard let messagesEngine else { return model.messagesUnreachable() }
            let generation = model.slideGeneration
            let flow = PassportHost.shared.introFlow(messages: messagesEngine(), presenter: self) { [weak self] in self?.music }
            let ended: () -> Void = { [weak self] in self?.model.passportEnded(.finished, generation: generation) }
            flow.onSignedIn = ended
            flow.onSignedUp = ended
            model.messagesFlow = flow
        } else if let flow = model.messagesFlow {
            model.messagesFlow = nil
            flow.onSignedIn = nil
            flow.onSignedUp = nil
            PassportHost.shared.introLeft(flow)
        }
    }

    /// Fades the intro away over the browser (whose keyboard is rising), then calls `completion`.
    public func dissolve(completion: @escaping () -> Void) {
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.introFinish)
        let reduce = Motion.prefersCrossfade
        UIView.animate(withDuration: reduce ? Motion.crossfadeDuration : 0.5, delay: 0, options: [.curveEaseInOut]) {
            self.view.alpha = 0
            if !reduce { self.dawn.transform = CGAffineTransform(scaleX: 1.06, y: 1.06) }
        } completion: { _ in
            Signposts.signposter.endInterval(Signposts.introFinish, interval)
            completion()
        }
    }
}

/// The intro's paper in one place: the ground under every step and the fill of its sheets (the
/// feature cards). The shared paper texture (DesignSystem `Paper`) is applied here and nowhere
/// else in the intro.
enum IntroPaper {
    /// The ground under the dawn and the steps.
    static func makeGround() -> UIView {
        let ground = UIView()
        Paper.apply(to: ground)
        ground.isUserInteractionEnabled = false
        return ground
    }

    /// A sheet of paper lying on the ground.
    static let sheet = Palette.surface
}
#endif
