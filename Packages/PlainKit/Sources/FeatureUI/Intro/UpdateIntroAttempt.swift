import BrowserCore
import Foundation
import os
import PerfSignposts

/// The rules of when an update intro shows, as pure functions (docs/research/update-intro.md §2,
/// §3).
public nonisolated enum UpdateIntroRules {
    /// The splash endings an update intro may follow (§3.1; owner, 2026-12-07): every one but
    /// `left`. A dive that ran to its end, one a touch, typing or a resize cut short (`skipped`:
    /// the splash keeps the touch that ends it, so that touch never acts on the app), and one
    /// whose pictures were late (`missed`). The app leaving the foreground (`left`) defers it to
    /// the next cold launch.
    public static let showingEndings: Set<String> = ["metal", "iris", "crossfade", "skipped", "missed", resumeEnding]

    /// The ending a return to Plain passes in place of a splash's (`UpdateIntroAttempt.resume`).
    public static let resumeEnding = "resume"

    /// Whether an attempt abandoned for `reason` (its `updateIntro.decide` reason) is tried again
    /// the next time Plain comes back to the front (owner bug, builds 2612191241 and 2612191358:
    /// the first launch after the update was cut short, and every later open was a return to a
    /// suspended Plain, never a cold launch, so the intro never showed). Not after the intro was
    /// found not needed or seen, an action during the splash made it pointless, or onboarding
    /// showed in this process: those are final for the launch, as before.
    public static func retries(after reason: String) -> Bool {
        if reason.hasPrefix("notNeeded:") { return false }
        return !["seen", "stillDue", "onboarded"].contains(reason)
    }

    /// Before the first frame, from values already in memory (§3.2): whether the launch may end
    /// in the current intro. True takes the browser's second keyboard hold.
    ///
    /// The first cold launch after an update with an unseen intro (owner, 2026-12-07), whatever it
    /// opens to (`.search`, `.searchOverLastTab` or `.lastTab`): a launch splash, no link or
    /// command. The forced test arguments skip the keys and the ships flag, never the splash or
    /// the link; `-PlainRespectUpdateIntroSeen` skips only the ships flag, so the "never twice"
    /// tests run in any build.
    public static func mightShow(
        current: UpdateIntro?, override: UpdateIntroOverride, introSeen: Bool, seen: Bool, onboardedThisLaunch: Bool,
        instanceMightShow: Bool, launchedForCommand: Bool, hasSplash: Bool
    ) -> Bool {
        guard let current, override != .off, !onboardedThisLaunch else { return false }
        guard hasSplash, !launchedForCommand else { return false }
        if override.forcesDue { return true }
        let ships = current.ships || override == .respectSeen
        return ships && introSeen && !seen && instanceMightShow
    }

    /// The intros the attempt may fall through to, in order, when an earlier one's check answers
    /// `.notNeeded` (§3.3, "Falling through"; owner bug, build 2612191241): the declared intros
    /// after `current` that are unseen, ship (or run under `-PlainRespectUpdateIntroSeen`) and
    /// whose `mightShow()` is true. None under a forced argument: it is about `current` alone.
    public static func followers(
        of current: UpdateIntro, declared: [UpdateIntro], override: UpdateIntroOverride,
        isSeen: (UpdateIntro) -> Bool, instanceMightShow: (UpdateIntro) -> Bool
    ) -> [UpdateIntro] {
        guard !override.forcesDue, override != .off else { return [] }
        return declared.filter { intro in
            intro.sequence > current.sequence && (intro.ships || override == .respectSeen) && !isSeen(intro)
                && instanceMightShow(intro)
        }
    }

    /// The splash ended before the check answered (a `missed` splash always does: it ends before
    /// the first frame, and the check starts after it; a scripted check answers as it starts):
    /// validation waits for the answer, at most `FixedChoices.updateIntroCheckWait`.
    public static func waitsForCheck(ending: String, check: UpdateIntroCheck?) -> Bool {
        showingEndings.contains(ending) && check == nil
    }

    /// The splash's end, or the check's answer after it (§3.4 validation, steps 1 to 6): nil to
    /// show, else the abandon reason for the `updateIntro.decide` signpost. `claimTipSlot` runs
    /// last, and only when every other step passed (it spends the launch's one tip).
    public static func validate(
        ending: String, check: UpdateIntroCheck?, override: UpdateIntroOverride, seen: Bool, stillDue: Bool,
        blocker: String?, claimTipSlot: () -> Bool
    ) -> String? {
        guard showingEndings.contains(ending) else { return "splash:\(ending)" }
        if !override.scriptsCheck, check != .show { return "late" }
        if !override.forcesDue {
            if seen { return "seen" }
            if !stillDue { return "stillDue" }
        }
        if let blocker { return blocker }
        return claimTipSlot() ? nil : "tipSlot"
    }
}

/// How a shown update intro closed (§3.4 "Closing").
public nonisolated enum UpdateIntroCloseReason: String, Sendable {
    case done, notNow, skip, escape
    /// An instance's own close (Messages: the account is banned).
    case banned
    /// A link, a widget, a shortcut, Spotlight, Handoff, an import or a new window arrived.
    case command
    /// The owner scene went away.
    case disconnected

    /// Removed at once, with no dissolve and no focus restore.
    public var isAbrupt: Bool { self == .command || self == .disconnected }
}

/// The scene that holds the attempt: the app's window scene with the launch splash.
@MainActor
public protocol UpdateIntroHost: AnyObject {
    /// Validation steps 4 and 5: nil when the scene is foreground active, no touch reached the
    /// app (the splash keeps the one that ends it), and its browser is still on its launch screen
    /// as the launch left it (the empty search, or the last tab with the bar resting); else
    /// `inactive`, `touched` or `busy`.
    func updateIntroBlocker() -> String?
    /// Validation step 6: the launch's one tip slot.
    func claimUpdateIntroTipSlot() -> Bool
    /// The launch search is as it was when the hold was taken: focus may come back to it. Never
    /// on a launch to the last tab: its page comes back with the bar resting.
    var updateIntroSearchUnchanged: Bool { get }
    /// Removes the `.updateIntro` keyboard hold (nothing when not held).
    func releaseUpdateIntroHold(reload: Bool)
    /// Step 7: builds the intro's window with `slides`, the ones this person needs, and makes it
    /// key and visible.
    func presentUpdateIntro(_ intro: UpdateIntro, slides: [UpdateIntroSlide], generation: Int)
    /// Takes the window down: an ordinary close dissolves it (focus first, when `restoreFocus`), a
    /// command or a disconnection removes it at once. Releases the hold (reloading the keyboard
    /// unless the close is abrupt), and calls
    /// `UpdateIntroAttempt.closed(generation:)` once the window is gone.
    func dismissUpdateIntro(_ reason: UpdateIntroCloseReason, restoreFocus: Bool, generation: Int)
}

/// The one update intro attempt of the process (§3.4): `pending → abandoned`, or
/// `pending → shown → closing → closed`. No phase moves back. Every callback carries the
/// generation and returns at once when it is stale or its phase does not allow it.
@MainActor
public final class UpdateIntroAttempt {
    public static let shared = UpdateIntroAttempt()

    public enum Phase: Equatable, Sendable {
        case idle, pending, abandoned, shown
        case closing(UpdateIntroCloseReason)
        case closed
    }

    public private(set) var phase = Phase.idle
    public private(set) var generation = 0
    public private(set) var intro: UpdateIntro?
    /// The intros still to try, in order, when the current one's check answers `.notNeeded`
    /// (`UpdateIntroRules.followers`). Each takes the same splash and the same check wait.
    private var followers: [UpdateIntro] = []
    private var override = UpdateIntroOverride.none
    private var answer: UpdateIntroCheck?
    private weak var host: (any UpdateIntroHost)?
    private var checkTask: Task<Void, Never>?
    /// The splash's ending while validation waits for the check (`waitsForCheck`).
    private var waitingEnding: String?
    private var waitTask: Task<Void, Never>?
    private var checkInterval: OSSignpostIntervalState?
    /// Why the last attempt was abandoned (its `decide` reason), for `resume`.
    public private(set) var abandonReason: String?
    /// The attempt began on a return to Plain (`resume`), not under a launch splash.
    public private(set) var isResuming = false
    /// The browser's keyboard is held down for the intro (taken before the first frame with
    /// `begin`). False on a return to Plain, and once a late check gave the keyboard back: the
    /// scene holds it again as the intro comes in.
    public private(set) var holdsKeyboard = false
    /// A command, import or new window arrived since a scene last went to the background
    /// (`sceneEnteredBackground`): that return opens it, never an intro over it.
    private var commandSinceLeft = false
    private let defaults: UserDefaults

    init(defaults: UserDefaults = TestIsolation.defaults) {
        self.defaults = defaults
    }

    /// Before the first frame, after `UpdateIntroRules.mightShow` said yes and the browser took
    /// its second keyboard hold. Once per process.
    @discardableResult
    public func begin(
        _ intro: UpdateIntro, followers: [UpdateIntro] = [], override: UpdateIntroOverride, host: any UpdateIntroHost
    ) -> Bool {
        guard phase == .idle else { return false }
        phase = .pending
        generation += 1
        self.intro = intro
        self.followers = followers
        self.override = override
        self.host = host
        holdsKeyboard = true
        Signposts.signposter.emitEvent(Signposts.updateIntroEligible, "\(intro.id, privacy: .public)")
        return true
    }

    /// Plain came back to the front (from the background) with no update intro shown in this
    /// process: the launch's attempt was abandoned for a reason that is not final
    /// (`UpdateIntroRules.retries`), or the launch had none (it opened for a link). The scene
    /// already checked `UpdateIntroRules.mightShow` for `intro` as of now. A new attempt begins:
    /// the check runs, and validation follows its answer as it follows a splash's end (at most
    /// `FixedChoices.updateIntroCheckWait`). Never under a forced argument (tests force a launch).
    @discardableResult
    public func resume(
        _ intro: UpdateIntro, followers: [UpdateIntro] = [], override: UpdateIntroOverride, host: any UpdateIntroHost,
        checkWait: Duration = FixedChoices.updateIntroCheckWait
    ) -> Bool {
        switch phase {
        case .idle: break
        case .abandoned:
            guard let abandonReason, UpdateIntroRules.retries(after: abandonReason) else { return false }
        case .pending, .shown, .closing, .closed: return false
        }
        guard !override.forcesDue, override != .off, !commandSinceLeft else { return false }
        phase = .pending
        generation += 1
        self.intro = intro
        self.followers = followers
        self.override = override
        self.host = host
        answer = nil
        checkTask = nil
        waitingEnding = nil
        abandonReason = nil
        isResuming = true
        holdsKeyboard = false
        Signposts.signposter.emitEvent(Signposts.updateIntroEligible, "\(intro.id, privacy: .public) resume")
        runCheck(intro)
        splashEnded(UpdateIntroRules.resumeEnding, checkWait: checkWait)
        return true
    }

    /// After the first frame: the intro's check runs off the main thread, during the splash.
    public func startCheck() {
        guard phase == .pending, let intro, answer == nil, checkTask == nil else { return }
        if override.scriptsCheck {
            answer = .show
            if let ending = waitingEnding { decide(ending) }
            return
        }
        runCheck(intro)
    }

    private func runCheck(_ intro: UpdateIntro) {
        let generation = generation
        let id = intro.id
        let eligibility = intro.eligibility
        checkInterval = Signposts.signposter.beginInterval(Signposts.updateIntroChecks, "\(id, privacy: .public)")
        checkTask = Task { [weak self] in
            let answer = await Task.detached(priority: .utility) { await eligibility.check() }.value
            self?.checkAnswered(answer, generation: generation, introID: id)
        }
    }

    /// The check's answer, hopped to the main actor. `introID`: the intro it answers for (nil in
    /// tests: the current one), so an answer for an intro already fallen through is ignored.
    func checkAnswered(_ answer: UpdateIntroCheck, generation: Int, introID: String? = nil) {
        // An answer for an intro already fallen through owns no interval and decides nothing.
        if let introID, introID != intro?.id { return }
        // A stale answer (an earlier attempt's check, cancelled) leaves this one's interval alone.
        guard generation == self.generation else { return }
        if let checkInterval {
            Signposts.signposter.endInterval(Signposts.updateIntroChecks, checkInterval, "\(String(describing: answer), privacy: .public)")
            self.checkInterval = nil
        }
        guard generation == self.generation, phase == .pending, let intro else { return }
        self.answer = answer
        switch answer {
        case .show:
            // The splash ended first: validate now.
            if let ending = waitingEnding { decide(ending) }
        case .notNeeded(let reason):
            UpdateIntroGate.markSeen(intro, defaults: defaults)
            // Not needed is final for this intro, never for the launch: the next unseen declared
            // intro checks now, under the same splash and the same check wait (a waiting splash
            // end keeps its deadline). At most one intro still shows: the attempt shows once.
            // Signposts: the attempt still decides once (`updateIntro.decide`, for the intro it
            // ends on); the fallen-through intro's answer is in its `updateIntro.checks` interval.
            guard let next = nextFollower() else { return abandon("notNeeded:\(reason)") }
            self.intro = next
            self.answer = nil
            checkTask = nil
            runCheck(next)
        case .notNow(let reason):
            // Not now keeps its turn: the later intros stay queued behind it (§1.2).
            abandon("notNow:\(reason)")
        }
    }

    /// Tests: returns once the wait for the check after the splash's end is over (late or not).
    func waitSettled() async {
        await waitTask?.value
    }

    /// Tests: returns once no check is running (a fall-through starts the next one).
    func checksSettled() async {
        var last: Task<Void, Never>?
        while let task = checkTask, task != last {
            last = task
            await task.value
        }
    }

    /// The next follower still unseen (another writer, such as a sign-in, may have marked one).
    private func nextFollower() -> UpdateIntro? {
        while !followers.isEmpty {
            let next = followers.removeFirst()
            if !UpdateIntroGate.isSeen(next, defaults: defaults) { return next }
        }
        return nil
    }

    /// The launch splash ended (`LaunchSplash.Ending`'s raw value): validate, then show or
    /// abandon. When the check has not answered yet, validation waits for it, at most
    /// `FixedChoices.updateIntroCheckWait`.
    public func splashEnded(_ ending: String, checkWait: Duration = FixedChoices.updateIntroCheckWait) {
        guard phase == .pending, waitingEnding == nil else { return }
        if UpdateIntroRules.waitsForCheck(ending: ending, check: answer) {
            waitingEnding = ending
            let generation = generation
            waitTask = Task { [weak self] in
                try? await Task.sleep(for: checkWait)
                guard !Task.isCancelled, let self, generation == self.generation else { return }
                self.checkIsLate()
            }
            return
        }
        decide(ending)
    }

    /// The check missed its wait (the first launch after an update is the slow one: cold caches,
    /// a migration, iCloud catching up; owner bug, build 2612191358). The person gets the
    /// keyboard now; the attempt stays pending, and when the answer comes it shows if the browser
    /// is still as the launch left it (validation step 5), else it waits for the next return to
    /// Plain (`resume`). Leaving, a command or the scene going still abandon it.
    private func checkIsLate() {
        guard phase == .pending, holdsKeyboard else { return }
        holdsKeyboard = false
        Signposts.signposter.emitEvent(Signposts.updateIntroLate, "\(self.intro?.id ?? "", privacy: .public)")
        host?.releaseUpdateIntroHold(reload: true)
    }

    /// Validation (§3.4 steps 1 to 6), then step 7 or the abandon.
    private func decide(_ ending: String) {
        guard phase == .pending, let intro, let host else { return }
        waitTask?.cancel()
        waitTask = nil
        let build = Signposts.signposter.beginInterval(Signposts.updateIntroBuild, "\(intro.id, privacy: .public)")
        // Chosen now, not with the check: an account made during the splash drops its page. Chosen
        // once: what validation passes is what shows. A forced run shows them all.
        let slides = override.forcesDue ? intro.slides : intro.eligibility.dueSlides(of: intro)
        let reason = UpdateIntroRules.validate(
            ending: ending, check: answer, override: override,
            seen: UpdateIntroGate.isSeen(intro, defaults: defaults), stillDue: !slides.isEmpty && intro.eligibility.stillDue(),
            blocker: host.updateIntroBlocker(),
            // A return to Plain is no launch: the slot is taken so no tip follows, but a tip
            // this process already showed never holds the intro back.
            claimTipSlot: { [isResuming] in host.claimUpdateIntroTipSlot() || isResuming }
        )
        if let reason {
            Signposts.signposter.endInterval(Signposts.updateIntroBuild, build, "abandoned")
            if slides.isEmpty { UpdateIntroGate.markSeen(intro, defaults: defaults) }
            abandon(reason)
            return
        }
        phase = .shown
        host.presentUpdateIntro(intro, slides: slides, generation: generation)
        UpdateIntroGate.markSeen(intro, defaults: defaults)
        UpdateIntroGate.markShownThisLaunch()
        if slides.contains(.defaultBrowser) { IntroGate.noteDefaultPageShown(defaults: defaults) }
        Signposts.signposter.endInterval(Signposts.updateIntroBuild, build, "shown")
        Signposts.signposter.emitEvent(Signposts.updateIntroDecide, "\(intro.id, privacy: .public) show")
        NotificationCenter.default.post(name: DefaultBrowserPrompts.changed, object: nil)
    }

    /// The one exit from `pending`: idempotent. The hold goes; a still-focused field gets its
    /// keyboard back unless a command (its page) or the scene leaving is the change.
    public func abandon(_ reason: String) {
        guard phase == .pending else { return }
        phase = .abandoned
        abandonReason = reason
        if let checkInterval {
            Signposts.signposter.endInterval(Signposts.updateIntroChecks, checkInterval, "abandoned")
            self.checkInterval = nil
        }
        checkTask?.cancel()
        checkTask = nil
        waitTask?.cancel()
        waitTask = nil
        let id = intro?.id ?? ""
        Signposts.signposter.emitEvent(Signposts.updateIntroDecide, "\(id, privacy: .public) \(reason, privacy: .public)")
        guard let host else { return }
        let abrupt = reason == "command" || reason == "disconnected"
        host.releaseUpdateIntroHold(reload: !abrupt)
    }

    /// A shown intro closes: the first call moves it to `closing`; a later one can only make it
    /// abrupt (a command or a disconnection cut the dissolve short). `generation` is the
    /// presentation's, so a late callback from an old one does nothing.
    public func close(_ reason: UpdateIntroCloseReason, generation: Int? = nil) {
        if let generation, generation != self.generation { return }
        guard let host else { return }
        switch phase {
        case .shown:
            phase = .closing(reason)
        case .closing(let current) where !current.isAbrupt && reason.isAbrupt:
            phase = .closing(reason)
        default:
            return
        }
        Signposts.signposter.emitEvent(Signposts.updateIntroEnd, "\(self.intro?.id ?? "", privacy: .public) \(reason.rawValue, privacy: .public)")
        let restore = !reason.isAbrupt && host.updateIntroSearchUnchanged
        host.dismissUpdateIntro(reason, restoreFocus: restore, generation: self.generation)
    }

    /// The window is gone: final.
    public func closed(generation: Int) {
        guard generation == self.generation, case .closing = phase else { return }
        phase = .closed
    }

    /// Any scene's command, import or new window, before it acts (§4.3): pending abandons, shown
    /// closes at once.
    public func commandArrived() {
        commandSinceLeft = true
        switch phase {
        case .pending: abandon("command")
        case .shown, .closing: close(.command)
        case .idle, .abandoned, .closed: break
        }
    }

    /// A scene went to the background: the commands its return may bring count from now.
    public func sceneEnteredBackground() {
        commandSinceLeft = false
    }

    /// The owner scene left the foreground (resigned active or went to the background): a pending
    /// attempt is over, for the next cold launch, even after its splash is gone (waiting for the
    /// check). A shown intro stays: it is there when the person comes back.
    public func sceneLeft(_ host: any UpdateIntroHost) {
        guard host === self.host, phase == .pending else { return }
        abandon("left")
    }

    /// A scene went away: only the owner scene's matters.
    public func sceneDisconnected(_ host: any UpdateIntroHost) {
        guard host === self.host else { return }
        switch phase {
        case .pending: abandon("disconnected")
        case .shown, .closing: close(.disconnected)
        case .idle, .abandoned, .closed: break
        }
    }

    /// Plain Dev and Debug only (`UpdateIntroReplay`): shows `intro` again now, over whatever the
    /// window shows, once any earlier attempt is over. Nothing is held, so nothing is restored.
    @discardableResult
    public func replay(_ intro: UpdateIntro, host: any UpdateIntroHost) -> Bool {
        switch phase {
        case .idle, .abandoned, .closed: break
        case .pending, .shown, .closing: return false
        }
        generation += 1
        self.intro = intro
        self.override = .show
        self.host = host
        answer = nil
        phase = .shown
        host.presentUpdateIntro(intro, slides: intro.slides, generation: generation)
        UpdateIntroGate.markSeen(intro, defaults: defaults)
        Signposts.signposter.emitEvent(Signposts.updateIntroDecide, "\(intro.id, privacy: .public) replay")
        return true
    }
}

/// Plain Dev and Debug builds: Settings > About's "Show Update Intro" plays the current update
/// intro again now (docs/decisions.md, "Update intros: replaying one"). A fresh install is a new
/// user, whose onboarding marks the intro seen, so without this the owner could never see it.
public nonisolated enum UpdateIntroReplay {
    /// Posted by the row; the scene in front shows it.
    public static let requested = Notification.Name("PlainUpdateIntroReplayRequested")

    /// Whether the row shows: Plain Dev (the `.dev` bundle id) or a Debug build, with an intro.
    public static var isAvailable: Bool {
        guard intro != nil else { return false }
        #if DEBUG
        return true
        #else
        return Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
        #endif
    }

    /// The intro due next, or the newest once all were seen: the owner looks at one more than once.
    public static var intro: UpdateIntro? { UpdateIntros.current ?? UpdateIntros.declared.last }

    public static func request() {
        NotificationCenter.default.post(name: requested, object: nil)
    }
}
