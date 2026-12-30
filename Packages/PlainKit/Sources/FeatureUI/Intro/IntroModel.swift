#if os(iOS)
import BrowserCore
import DesignSystem
import Observation
import os
import PerfSignposts
import SwiftUI
import UIKit

/// The intro's state. The view controller owns it; the SwiftUI steps read and change it.
@Observable
final class IntroModel {
    enum Step: String, CaseIterable {
        case promise, inside, icon, blocking, browseForMe, defaultBrowser, messages
        /// An update intro's slide, never onboarding's.
        case packages

        /// The pages after the tour that set something up. Skip leads to them, and Not Now is each one's
        /// own way on.
        var isSetup: Bool { self == .defaultBrowser || self == .messages }
    }

    /// The first-run intro, or an update intro: the same steps, views and motion, with fixed slides,
    /// "New in Plain" in the rings' place, Skip only between slides, and "Done" at the end.
    enum Flavor {
        case firstRun
        case update(UpdateIntro)
    }

    let flavor: Flavor
    var isUpdate: Bool { if case .update = flavor { true } else { false } }

    /// The steps in order. Browse for Me only where Apple Intelligence can run (`IntroSetup`),
    /// decided once before the first step; the icon step only where the icon can change
    /// (`AppIconSupport`); the default-browser step only when its prompts are on.
    private(set) var steps: [Step]
    private(set) var step: Step?
    var blockingOn = false
    /// The demo has run its one automatic flip.
    var blockingDemoPlayed = false
    var icon: AppIconChoice
    var iconPreviews: [AppIconChoice: UIImage] = [:]
    /// The safe area's height, set by the view controller: the steps leave room for the dawn
    /// from it (`IntroLayout`).
    var safeHeight: CGFloat = 0
    /// Set by the view controller in the same pass that places the dawn and the mark.
    var mode = IntroLayout.Mode.phone
    /// The safe area's leading x in the view: the wide mode's columns are in the view's coordinates,
    /// the steps in the safe area's.
    var safeMinX: CGFloat = 0
    /// What the top row over the words keeps clear at its end for the clock beside a fold
    /// (`IntroLayout.words`); 0 everywhere else.
    var wordsRowInset: CGFloat = 0
    /// The page the steps are on (`IntroLayout.spread`): its top from the safe area's top, and its
    /// height.
    var spreadTop: CGFloat = 0
    var spreadHeight: CGFloat = 0
    /// The step that was on screen when the mode last changed (a fold, an unfold, a rotation): its
    /// parts are rebuilt in the new arrangement and show at once instead of arriving again.
    var modeChangedOnStep: Step?
    /// The window can be a foldable's (`IntroRules.showsUnfoldRow`): only then does "What's inside"
    /// promise two pages side by side.
    var canUnfold = false
    /// The on-device model's last answer; nil until the first one.
    private(set) var aiAvailability: AIAvailability?
    /// Apple Intelligence became ready while the intro was up: the step shows its check mark.
    private(set) var aiBecameReady = false
    var browseDemoPlayed = false
    /// The Packages demo has played: a fold rebuilds the step at its end, never plays it again.
    var packagesDemoPlayed = false

    @ObservationIgnored var onStepChange: ((Step?) -> Void)?
    /// Runs once at the end; true for a completion (Let's Go), false for Skip and Not Now.
    @ObservationIgnored var onFinish: ((Bool) -> Void)?
    @ObservationIgnored private var didFinish = false
    private(set) var exitReason = UpdateIntroCloseReason.done

    // MARK: Default browser (DefaultBrowserStep)

    /// What the default-browser page shows. `away` (in Settings) looks as `asking` does.
    enum DefaultPage {
        case asking, away
        /// The system said Plain is the default (or Plain Dev's rehearsal).
        case done
        /// The system was not asked or gave no answer: the page claims nothing, and goes on.
        case unknown
    }

    private(set) var defaultPage = DefaultPage.asking
    private(set) var defaultTrip: DefaultBrowserStatus.Trip?
    /// Plain Dev can't be the default: its button plays the answered page.
    @ObservationIgnored let rehearsesDefault: Bool
    /// Opens the system's Default Apps list and says whether it opened.
    @ObservationIgnored var openDefaultApps: (@escaping @MainActor (Bool) -> Void) -> Void = {
        DefaultBrowserPrompts.openDefaultApps(opened: $0)
    }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let resumeStep: Step?

    // MARK: Messages (IntroMessagesStep)

    /// The step's sign-in, made by the view controller when the step comes and dropped when it goes.
    var messagesFlow: PassportFlow?
    private(set) var messagesLine: String?
    /// Bumped whenever a step is left and at the end: a callback from a step that was left draws
    /// nothing and cannot advance.
    private(set) var slideGeneration = 0

    /// A field of the sign-in is open (the keyboard is up).
    var messagesEngaged: Bool { messagesFlow?.formPhase.isEngaged ?? false }

    /// The dawn window closes to a band for the keyboard (`IntroLayout.windowHeight`).
    var typingOnPhone: Bool { mode == .phone && step == .messages && messagesEngaged }

    /// The sign-in's own Not Now is out of sight: a field is open and it doesn't fit over the
    /// keyboard. The top row has it meanwhile, where there is no Skip: there is always a way on.
    var formHidesNotNow = false {
        didSet { if formHidesNotNow != oldValue { onTypingChange?() } }
    }
    var showsTopNotNow: Bool { step == .messages && formHidesNotNow && !showsSkip }

    /// The view controller moves the dawn window when `typingOnPhone` changes.
    @ObservationIgnored var onTypingChange: (() -> Void)?

    init(
        defaultBrowserStep: Bool, iconStep: Bool, icon: AppIconChoice, messagesStep: Bool = IntroModel.offersMessagesStep(),
        resumeStep: Step? = nil, rehearsesDefault: Bool = false, defaults: UserDefaults = TestIsolation.defaults
    ) {
        flavor = .firstRun
        self.resumeStep = resumeStep
        self.rehearsesDefault = rehearsesDefault
        self.defaults = defaults
        steps = Self.initialSteps(defaultBrowserStep: defaultBrowserStep, iconStep: iconStep, messagesStep: messagesStep)
        self.icon = icon
    }

    /// An update intro: its slides, fixed. No icon step, so the icon is only the mark's colors.
    init(
        update intro: UpdateIntro, slides: [Step], icon: AppIconChoice, rehearsesDefault: Bool = false,
        defaults: UserDefaults = TestIsolation.defaults
    ) {
        flavor = .update(intro)
        resumeStep = nil
        self.rehearsesDefault = rehearsesDefault
        self.defaults = defaults
        steps = slides
        self.icon = icon
    }

    /// An isolated test run gets the step only with `-PlainIntroMessages` (Debug).
    static func offersMessagesStep(arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        if TestIsolation.mode(for: arguments) != .off {
            #if DEBUG
            return arguments.contains("-PlainIntroMessages")
            #else
            return false
            #endif
        }
        return FixedChoices.updateIntroMessagesShips
    }

    /// The steps before the model's answer (Browse for Me is added by `setAIAvailability`).
    static func initialSteps(defaultBrowserStep: Bool, iconStep: Bool, messagesStep: Bool = false) -> [Step] {
        Step.allCases.filter { step in
            switch step {
            case .browseForMe: false
            case .icon: iconStep
            case .messages: messagesStep
            case .defaultBrowser: defaultBrowserStep
            case .promise, .inside, .blocking: true
            case .packages: false
            }
        }
    }

    /// Skip shows on the tour's steps, never on a setup page (Not Now is the way on there), and on
    /// every update slide but the last.
    var showsSkip: Bool {
        if let step, isSetupPage(step) { return false }
        return !isUpdate || (steps.count > 1 && !isLastStep)
    }

    /// The step is one of the setup pages, in the intro or in the update intro made of them: its top
    /// row says "Setup". Messages' own update intro shows the same account page as news.
    func isSetupPage(_ step: Step) -> Bool {
        guard step.isSetup else { return false }
        if case .update(let intro) = flavor { return intro.id == UpdateIntro.setup.id }
        return true
    }

    /// Onboarding's tour and its setup pages are counted apart, so nobody who skipped the tour takes
    /// the setup for more of it.
    func rings(for step: Step) -> [Step] {
        isUpdate ? steps : steps.filter { $0.isSetup == step.isSetup }
    }

    var browseForMe: IntroSetup.BrowseForMe? { aiAvailability.flatMap(IntroSetup.browseForMe) }

    /// A new answer from the model. Before the first step it decides whether the Browse for Me step
    /// is in the intro; later it only changes what the step shows, so the steps never change under
    /// the user.
    func setAIAvailability(_ answer: AIAvailability) {
        guard answer != aiAvailability, !isUpdate else { return }
        let before = aiAvailability
        if step == nil, !didFinish {
            let wanted = IntroSetup.browseForMe(answer) != nil
            if wanted, !steps.contains(.browseForMe), let blocking = steps.firstIndex(of: .blocking) {
                steps.insert(.browseForMe, at: blocking + 1)
            } else if !wanted {
                steps.removeAll { $0 == .browseForMe }
            }
        }
        if answer == .available, let before, before != .available, steps.contains(.browseForMe), step != nil {
            withAnimation(Motion.prefersCrossfade ? IntroMotion.crossfade : IntroMotion.enter) {
                aiAvailability = answer
                aiBecameReady = true
            }
        } else {
            withAnimation(IntroMotion.crossfade) { aiAvailability = answer }
        }
    }

    /// The system said Plain already is the default browser: the step leaves the intro, unless it is
    /// on screen.
    func dropDefaultBrowserStep() {
        // Once it was reached it stays, so the pages after it keep their count.
        guard !didFinish, let page = steps.firstIndex(of: .defaultBrowser) else { return }
        if let step, let here = steps.firstIndex(of: step), here >= page { return }
        steps.remove(at: page)
    }

    var isLastStep: Bool { step == steps.last }
    var onwardTitle: String { isLastStep ? (isUpdate ? String(localized: "Done") : String(localized: "Let’s Go")) : String(localized: "Next") }
    var onwardIdentifier: String { isLastStep ? (isUpdate ? "updateIntroDone" : "introLetsGo") : "introNext" }

    /// Opens Settings at Apple Intelligence.
    @ObservationIgnored var openAppleIntelligenceSettings: () -> Void = { AppleIntelligenceSettings.open() }

    /// Decided when the tap lands, so a tap as the step turns ready goes on and never opens Settings
    /// again.
    func browseForMeMainTapped() {
        if browseForMe == .turnOn { openAppleIntelligenceSettings() } else { next() }
    }

    func start() {
        guard step == nil, !didFinish else { return }
        if let start = Self.debugStart(in: steps) { return go(to: start) }
        guard let resumeStep else { return go(to: steps.first) }
        if let next = Self.resumed(at: resumeStep, in: steps) {
            // Killed while the person was in Settings: the page still waits for that answer.
            if next == .defaultBrowser, let trip = DefaultBrowserStatus.pendingTrip(defaults: defaults) {
                defaultTrip = trip
                defaultPage = .away
            }
            go(to: next)
        } else {
            finish(completed: false)
        }
    }

    /// Where an intro cut short on `step` goes on: there, or at the next setup page if that one no
    /// longer applies; nil when none is left.
    static func resumed(at step: Step, in steps: [Step]) -> Step? {
        let order = Step.allCases
        guard let from = order.firstIndex(of: step) else { return nil }
        return steps.first { candidate in candidate.isSetup && order.firstIndex(of: candidate).map { $0 >= from } == true }
    }

    /// Debug, isolated runs only: `-PlainIntroStart <step>` opens the intro on that step.
    private static func debugStart(in steps: [Step]) -> Step? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainIntroStart"),
              index + 1 < arguments.count, let step = Step(rawValue: arguments[index + 1]), steps.contains(step)
        else { return nil }
        return step
        #else
        return nil
        #endif
    }

    func next() {
        guard let step, let index = steps.firstIndex(of: step) else { return }
        if index + 1 < steps.count {
            go(to: steps[index + 1])
        } else {
            finish()
        }
    }

    var resumes: Bool { resumeStep != nil }

    /// Onboarding's Skip goes to the first setup page, and with none ends the intro, as an
    /// update intro's Skip does.
    func skip() {
        Signposts.signposter.emitEvent(Signposts.introSkip, "\(self.step?.rawValue ?? "splash", privacy: .public)")
        if !isUpdate, step?.isSetup != true, let setup = steps.first(where: \.isSetup) {
            go(to: setup)
        } else {
            finish(completed: false, reason: .skip)
        }
    }

    // MARK: Default browser

    /// By what the page says as the tap lands: a trip to Settings while it asks, the way on after.
    func defaultMainTapped() {
        guard step == .defaultBrowser else { return }
        switch defaultPage {
        case .done, .unknown:
            next()
        case .asking, .away:
            if rehearsesDefault { return defaultProven() }
            let trip = DefaultBrowserStatus.beginIntroTrip(defaults: defaults)
            // Tapped twice, it is one trip: the first tap's.
            if trip.asked == nil || defaultTrip?.asked != trip.asked { defaultTrip = trip }
            defaultPage = .away
            openDefaultApps { [weak self, defaults] opened in
                guard !opened else { return }
                DefaultBrowserStatus.cancelIntroTrip(trip, defaults: defaults)
                guard let self, !trip.isRepeat, defaultTrip == trip, defaultPage == .away else { return }
                defaultTrip = nil
                defaultPage = .asking
            }
        }
    }

    /// One for an earlier trip, or after the page was left, draws nothing.
    func returnedFromSettings(_ answer: DefaultBrowserStatus.TripAnswer, trip: DefaultBrowserStatus.Trip) {
        guard step == .defaultBrowser, defaultPage == .away, defaultTrip == trip else { return }
        switch answer {
        case .isDefault: defaultProven()
        case .notDefault:
            defaultTrip = nil
            defaultPage = .asking
        // The trip is kept: another window may still prove it.
        case .unknown: defaultPage = .unknown
        }
    }

    /// A read this page did not ask for says Plain is the default. During or after a trip, only one
    /// from after it began counts.
    func defaultFoundProven() {
        switch defaultPage {
        case .asking: defaultProven()
        case .away, .unknown:
            if let defaultTrip, DefaultBrowserStatus.proves(defaultTrip, defaults: defaults) { defaultProven() }
        case .done: break
        }
    }

    /// The one way into `done`.
    private func defaultProven() {
        guard step == .defaultBrowser, defaultPage != .done else { return }
        defaultTrip = nil
        defaultPage = .done
        Haptic.success.play()
    }

    /// Only while it asks (it fades with the answer).
    func defaultNotNow() {
        guard step == .defaultBrowser, defaultPage == .asking || defaultPage == .away else { return }
        // Nobody waits for the trip's answer any more: the system isn't asked for it.
        if let asked = defaultTrip?.asked { DefaultBrowserStatus.cancelAskOnReturn(asked, defaults: defaults) }
        defaultTrip = nil
        notNow()
    }

    // MARK: Messages

    func messagesUnreachable() {
        messagesLine = messagesUnreachableLine
    }

    /// A step that was left in the meantime takes nothing from it.
    func passportEnded(_ outcome: PassportSignInOutcome, generation: Int) {
        guard generation == slideGeneration, step == .messages, !didFinish else { return }
        switch outcome {
        case .finished:
            next()
        case .notNow:
            messagesNotNow()
        case .banned:
            if isUpdate { finish(completed: false, reason: .banned) } else { next() }
        }
    }

    /// A link arrived: the intro is over, and nothing a step started draws again.
    func cut() {
        didFinish = true
        slideGeneration += 1
    }

    /// Not Now: on to the next step, or the end on the last one (no completion).
    func messagesNotNow() {
        Signposts.signposter.emitEvent(Signposts.introMessagesAction, "notNow")
        notNow()
    }

    func notNow() {
        if isLastStep { finish(completed: false, reason: .notNow) } else { next() }
    }

    /// The escape gesture or Esc: Skip where it shows, else the step's own way out.
    func escape() {
        guard step != nil, !didFinish else { return }
        if showsSkip {
            skip()
        } else if step == .messages {
            notNow()
        } else if step == .defaultBrowser {
            switch defaultPage {
            case .asking, .away: defaultNotNow()
            case .done: next()
            case .unknown: notNow()
            }
        } else {
            finish(completed: false, reason: .escape)
        }
    }

    /// Let's Go plays the one success that marks a completion; Skip and Not Now end it silently.
    func finish(completed: Bool = true, reason: UpdateIntroCloseReason? = nil) {
        guard !didFinish else { return }
        didFinish = true
        exitReason = reason ?? (completed ? .done : .notNow)
        slideGeneration += 1
        if completed { Haptic.success.play() }
        go(to: nil)
        onFinish?(completed)
    }

    private func go(to next: Step?) {
        if next != step {
            slideGeneration += 1
            messagesLine = nil
            formHidesNotNow = false
        }
        withAnimation(Motion.prefersCrossfade ? IntroMotion.crossfade : IntroMotion.exit) { step = next }
        onStepChange?(next)
        guard let next else { return }
        let interval = Signposts.signposter.beginAnimationInterval(Signposts.introStep, "\(next.rawValue, privacy: .public)")
        Task {
            try? await Task.sleep(for: .seconds(IntroMotion.stepSettle))
            Signposts.signposter.endInterval(Signposts.introStep, interval)
        }
    }

    /// The system takes one icon change at a time: picks wait for it.
    private(set) var isChangingIcon = false

    /// Shows the pick at once, then asks the system; a refusal puts the old choice back.
    func pick(_ choice: AppIconChoice) {
        guard choice != icon, !isChangingIcon else { return }
        let previous = icon
        icon = choice
        isChangingIcon = true
        Haptic.selection.play()
        Task {
            let changed = await AppIcons.set(choice)
            isChangingIcon = false
            if !changed {
                icon = previous
                Haptic.nothingThere.play()
            }
        }
    }

    /// The Home Screen icon in the default page's route line, where no icon step decoded it.
    func loadRouteIcon() async {
        guard steps.contains(.defaultBrowser), iconPreviews[icon] == nil else { return }
        let choice = icon
        iconPreviews[choice] = await AppIcons.preview(choice)
    }

    func loadPreviews() async {
        guard steps.contains(.icon) else { return }
        for choice in AppIconChoice.allCases where iconPreviews[choice] == nil {
            iconPreviews[choice] = await AppIcons.preview(choice)
        }
    }
}

extension UpdateIntroSlide {
    var step: IntroModel.Step {
        switch self {
        case .messages: .messages
        case .defaultBrowser: .defaultBrowser
        case .inside: .inside
        case .packages: .packages
        }
    }
}

/// The intro's motion.
enum IntroMotion {
    /// A step leaving: it fades as it rises a little.
    static let exit = Animation.smooth(duration: 0.3)
    /// A step's parts arriving, one after another.
    static let enter = Animation.spring(duration: 0.42, bounce: 0)
    /// The first part starts after the old step is half gone, so the paper is never empty for long.
    static let enterDelay: Double = 0.12
    /// Between one part and the next.
    static let stagger: Double = 0.065
    /// When a step change has settled (for its signpost): the last part's arrival.
    static let stepSettle: Double = 0.72
    static let crossfade = Motion.crossfadeAnimation
    /// How far a part rises as it arrives, and how far a leaving step lifts.
    static let rise: CGFloat = 16
    static let lift: CGFloat = 10
    static let dawn = Animation.spring(duration: dawnDuration, bounce: 0)
    static let dawnDuration: Double = 0.85
    /// The window changing shape between steps: quicker, so it is out of the way before the next
    /// headline arrives.
    static let dawnStep = Animation.spring(duration: 0.42, bounce: 0)
    static let reflow = Animation.spring(duration: 0.55, bounce: 0)
    /// The longest the first step waits after the splash for the model's answer.
    static let aiAnswerWait: Duration = .milliseconds(400)
    /// How often the Browse for Me step reads the answer again while the model is getting ready.
    static let aiRecheck: Duration = .seconds(2)
}
#endif
