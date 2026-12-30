import BrowserCore
import Foundation
import os
import PerfSignposts

/// The rules of when an update intro shows, as pure functions.
public nonisolated enum UpdateIntroRules {
    /// The splash endings an update intro may follow: every one but `left` (the app leaving the
    /// foreground), which defers it. A splash cut short (`skipped`) keeps the touch that ends it, so
    /// that touch never acts on the app.
    public static let showingEndings: Set<String> = ["metal", "iris", "crossfade", "skipped", "missed", resumeEnding]

    /// The ending a return to Plain passes in place of a splash's (`UpdateIntroAttempt.resume`).
    public static let resumeEnding = "resume"

    /// Whether an attempt abandoned for `reason` is tried again the next time Plain comes back to the
    /// front: later opens can all be returns to a suspended Plain, never cold launches. Final for the
    /// launch once the intro was found not needed or seen, an action made it pointless, or onboarding
    /// showed.
    public static func retries(after reason: String) -> Bool {
        if reason.hasPrefix("notNeeded:") { return false }
        return !["seen", "stillDue", "onboarded"].contains(reason)
    }

    /// Before the first frame, from values already in memory: whether the launch may end in the
    /// current intro. True takes the browser's second keyboard hold.
    ///
    /// It needs an unseen intro, a launch splash, and no link or command. The forced test arguments
    /// skip the keys and the ships flag, never the splash or the link; `-PlainRespectUpdateIntroSeen`
    /// skips only the ships flag.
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
    /// `.notNeeded`: those declared after `current` that are unseen, ship and might show. None under
    /// a forced argument.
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

    /// The splash ended before the check answered: validation waits for the answer, at most
    /// `FixedChoices.updateIntroCheckWait`.
    public static func waitsForCheck(ending: String, check: UpdateIntroCheck?) -> Bool {
        showingEndings.contains(ending) && check == nil
    }

    /// Validation at the splash's end, or at the check's answer after it: nil to show, else the
    /// abandon reason for the `updateIntro.decide` signpost. `claimTipSlot` runs last, and only when
    /// every other step passed: it spends the launch's one tip.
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
    /// Nil when the scene is foreground active, no touch reached the app, and its browser is still on
    /// its launch screen as the launch left it; else `inactive`, `touched` or `busy`.
    func updateIntroBlocker() -> String?
    /// The launch's one tip slot.
    func claimUpdateIntroTipSlot() -> Bool
    /// The launch search is as it was when the hold was taken: focus may come back to it. Never on a
    /// launch to the last tab.
    var updateIntroSearchUnchanged: Bool { get }
    func releaseUpdateIntroHold(reload: Bool)
    /// Step 7: builds the intro's window with `slides`, the ones this person needs, and makes it
    /// key and visible.
    func presentUpdateIntro(_ intro: UpdateIntro, slides: [UpdateIntroSlide], generation: Int)
    /// Takes the window down: an ordinary close dissolves it (focus first, when `restoreFocus`), a
    /// command or a disconnection removes it at once. Releases the hold, and calls
    /// `UpdateIntroAttempt.closed(generation:)` once the window is gone.
    func dismissUpdateIntro(_ reason: UpdateIntroCloseReason, restoreFocus: Bool, generation: Int)
}

/// The one update intro attempt of the process: `pending → abandoned`, or `pending → shown →
/// closing → closed`. No phase moves back. Every callback carries the generation and does nothing
/// when it is stale.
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
    /// The browser's keyboard is held down for the intro. False on a return to Plain, and once a late
    /// check gave the keyboard back: the scene holds it again as the intro comes in.
    public private(set) var holdsKeyboard = false
    /// A command, import or new window arrived since a scene last went to the background
    /// (`sceneEnteredBackground`): that return opens it, never an intro over it.
    private var commandSinceLeft = false
    private let defaults: UserDefaults

    init(defaults: UserDefaults = TestIsolation.defaults) {
        self.defaults = defaults
    }

    /// Before the first frame, after `UpdateIntroRules.mightShow` said yes. Once per process.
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

    /// Plain came back to the front with no update intro shown in this process, and the launch's
    /// attempt was abandoned for a reason that is not final, or it had none. The caller already
    /// checked `UpdateIntroRules.mightShow` for `intro` as of now. Validation follows the check's
    /// answer as it follows a splash's end. Never under a forced argument.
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

    /// The check's answer. `introID`: the intro it answers for, so an answer for an intro already
    /// fallen through is ignored; nil means the current one.
    func checkAnswered(_ answer: UpdateIntroCheck, generation: Int, introID: String? = nil) {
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
            if let ending = waitingEnding { decide(ending) }
        case .notNeeded(let reason):
            UpdateIntroGate.markSeen(intro, defaults: defaults)
            // Not needed is final for this intro, never for the launch: the next unseen intro checks now,
            // under the same splash and the same wait. At most one intro still shows, and the attempt still
            // decides once.
            guard let next = nextFollower() else { return abandon("notNeeded:\(reason)") }
            self.intro = next
            self.answer = nil
            checkTask = nil
            runCheck(next)
        case .notNow(let reason):
            // Not now keeps its turn: the later intros stay queued behind it.
            abandon("notNow:\(reason)")
        }
    }

    func waitSettled() async {
        await waitTask?.value
    }

    func checksSettled() async {
        var last: Task<Void, Never>?
        while let task = checkTask, task != last {
            last = task
            await task.value
        }
    }

    /// Another writer, such as a sign-in, may have marked one seen.
    private func nextFollower() -> UpdateIntro? {
        while !followers.isEmpty {
            let next = followers.removeFirst()
            if !UpdateIntroGate.isSeen(next, defaults: defaults) { return next }
        }
        return nil
    }

    /// The launch splash ended (`LaunchSplash.Ending`'s raw value): validate, then show or abandon.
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

    /// The check missed its wait (the first launch after an update is the slow one). The person gets
    /// the keyboard now; the attempt stays pending, and when the answer comes it shows if the browser
    /// is still as the launch left it, else it waits for the next return to Plain. Leaving, a command
    /// or the scene going still abandon it.
    private func checkIsLate() {
        guard phase == .pending, holdsKeyboard else { return }
        holdsKeyboard = false
        Signposts.signposter.emitEvent(Signposts.updateIntroLate, "\(self.intro?.id ?? "", privacy: .public)")
        host?.releaseUpdateIntroHold(reload: true)
    }

    private func decide(_ ending: String) {
        guard phase == .pending, let intro, let host else { return }
        waitTask?.cancel()
        waitTask = nil
        let build = Signposts.signposter.beginInterval(Signposts.updateIntroBuild, "\(intro.id, privacy: .public)")
        // Chosen now, not with the check: an account made during the splash drops its page. A forced run
        // shows them all.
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

    /// The first call moves it to `closing`; a later one can only make it abrupt. `generation` is the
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

    public func closed(generation: Int) {
        guard generation == self.generation, case .closing = phase else { return }
        phase = .closed
    }

    /// Any scene's command, import or new window, before it acts: pending abandons, shown closes at
    /// once.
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

    /// The owner scene left the foreground: a pending attempt is over, even after its splash is gone.
    /// A shown intro stays.
    public func sceneLeft(_ host: any UpdateIntroHost) {
        guard host === self.host, phase == .pending else { return }
        abandon("left")
    }

    /// Only the owner scene's matters.
    public func sceneDisconnected(_ host: any UpdateIntroHost) {
        guard host === self.host else { return }
        switch phase {
        case .pending: abandon("disconnected")
        case .shown, .closing: close(.disconnected)
        case .idle, .abandoned, .closed: break
        }
    }
}
