import BrowserCore
import Foundation
import os
import PerfSignposts

/// The rules of when an update intro shows, as pure functions (docs/research/update-intro.md §2,
/// §3).
public nonisolated enum UpdateIntroRules {
    /// The splash endings that ran to their end: a calm startup (§3.1).
    public static let naturalEndings: Set<String> = ["metal", "iris", "crossfade"]

    /// Before the first frame, from values already in memory (§3.2): whether the launch may end
    /// in the current intro. True takes the browser's second keyboard hold.
    ///
    /// The calm startup's first half is here: a launch splash, no link or command, opening to a
    /// search (never the last tab). The forced test arguments skip the keys and the ships flag,
    /// never the calm startup; `-PlainRespectUpdateIntroSeen` skips only the ships flag, so the
    /// "never twice" tests run in any build.
    public static func mightShow(
        current: UpdateIntro?, override: UpdateIntroOverride, introSeen: Bool, seen: Bool, onboardedThisLaunch: Bool,
        instanceMightShow: Bool, opening: OpeningScreen, launchedForCommand: Bool, hasSplash: Bool
    ) -> Bool {
        guard let current, override != .off, !onboardedThisLaunch else { return false }
        guard hasSplash, !launchedForCommand, opening != .lastTab else { return false }
        if override.forcesDue { return true }
        let ships = current.ships || override == .respectSeen
        return ships && introSeen && !seen && instanceMightShow
    }

    /// The splash's end (§3.4 validation, steps 1 to 6): nil to show, else the abandon reason for
    /// the `updateIntro.decide` signpost. `claimTipSlot` runs last, and only when every other step
    /// passed (it spends the launch's one tip).
    public static func validate(
        ending: String, check: UpdateIntroCheck?, override: UpdateIntroOverride, seen: Bool, stillDue: Bool,
        blocker: String?, claimTipSlot: () -> Bool
    ) -> String? {
        guard naturalEndings.contains(ending) else { return "splash:\(ending)" }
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
    /// Validation steps 4 and 5: nil when the scene is foreground active and its browser is still
    /// in its untouched launch search; else `inactive` or `busy`.
    func updateIntroBlocker() -> String?
    /// Validation step 6: the launch's one tip slot.
    func claimUpdateIntroTipSlot() -> Bool
    /// The launch search is as it was when the hold was taken: focus may come back to it.
    var updateIntroSearchUnchanged: Bool { get }
    /// Removes the `.updateIntro` keyboard hold (nothing when not held).
    func releaseUpdateIntroHold(reload: Bool)
    /// Step 7: builds the intro's window and makes it key and visible.
    func presentUpdateIntro(_ intro: UpdateIntro, generation: Int)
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
    private var override = UpdateIntroOverride.none
    private var answer: UpdateIntroCheck?
    private weak var host: (any UpdateIntroHost)?
    private var checkTask: Task<Void, Never>?
    private var checkInterval: OSSignpostIntervalState?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = TestIsolation.defaults) {
        self.defaults = defaults
    }

    /// Before the first frame, after `UpdateIntroRules.mightShow` said yes and the browser took
    /// its second keyboard hold. Once per process.
    @discardableResult
    public func begin(_ intro: UpdateIntro, override: UpdateIntroOverride, host: any UpdateIntroHost) -> Bool {
        guard phase == .idle else { return false }
        phase = .pending
        generation += 1
        self.intro = intro
        self.override = override
        self.host = host
        Signposts.signposter.emitEvent(Signposts.updateIntroEligible, "\(intro.id, privacy: .public)")
        return true
    }

    /// After the first frame: the intro's check runs off the main thread, during the splash.
    public func startCheck() {
        guard phase == .pending, let intro, answer == nil, checkTask == nil else { return }
        if override.scriptsCheck {
            answer = .show
            return
        }
        let generation = generation
        let eligibility = intro.eligibility
        checkInterval = Signposts.signposter.beginInterval(Signposts.updateIntroChecks, "\(intro.id, privacy: .public)")
        checkTask = Task { [weak self] in
            let answer = await Task.detached(priority: .utility) { await eligibility.check() }.value
            self?.checkAnswered(answer, generation: generation)
        }
    }

    /// The check's answer, hopped to the main actor.
    func checkAnswered(_ answer: UpdateIntroCheck, generation: Int) {
        if let checkInterval {
            Signposts.signposter.endInterval(Signposts.updateIntroChecks, checkInterval, "\(String(describing: answer), privacy: .public)")
            self.checkInterval = nil
        }
        guard generation == self.generation, phase == .pending, let intro else { return }
        self.answer = answer
        switch answer {
        case .show:
            break
        case .notNeeded(let reason):
            UpdateIntroGate.markSeen(intro, defaults: defaults)
            abandon("notNeeded:\(reason)")
        case .notNow(let reason):
            abandon("notNow:\(reason)")
        }
    }

    /// The launch splash ended (`LaunchSplash.Ending`'s raw value): validate, then show or abandon.
    public func splashEnded(_ ending: String) {
        guard phase == .pending, let intro, let host else { return }
        let build = Signposts.signposter.beginInterval(Signposts.updateIntroBuild, "\(intro.id, privacy: .public)")
        let reason = UpdateIntroRules.validate(
            ending: ending, check: answer, override: override,
            seen: UpdateIntroGate.isSeen(intro, defaults: defaults), stillDue: intro.eligibility.stillDue(),
            blocker: host.updateIntroBlocker(), claimTipSlot: { host.claimUpdateIntroTipSlot() }
        )
        if let reason {
            Signposts.signposter.endInterval(Signposts.updateIntroBuild, build, "abandoned")
            abandon(reason)
            return
        }
        phase = .shown
        host.presentUpdateIntro(intro, generation: generation)
        UpdateIntroGate.markSeen(intro, defaults: defaults)
        UpdateIntroGate.markShownThisLaunch()
        Signposts.signposter.endInterval(Signposts.updateIntroBuild, build, "shown")
        Signposts.signposter.emitEvent(Signposts.updateIntroDecide, "\(intro.id, privacy: .public) show")
        NotificationCenter.default.post(name: DefaultBrowserPrompts.changed, object: nil)
    }

    /// The one exit from `pending`: idempotent. The hold goes; a still-focused field gets its
    /// keyboard back unless a command (its page) or the scene leaving is the change.
    public func abandon(_ reason: String) {
        guard phase == .pending else { return }
        phase = .abandoned
        checkTask?.cancel()
        checkTask = nil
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
        switch phase {
        case .pending: abandon("command")
        case .shown, .closing: close(.command)
        case .idle, .abandoned, .closed: break
        }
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
        host.presentUpdateIntro(intro, generation: generation)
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
        guard UpdateIntros.current != nil else { return false }
        #if DEBUG
        return true
        #else
        return Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
        #endif
    }

    public static func request() {
        NotificationCenter.default.post(name: requested, object: nil)
    }
}
