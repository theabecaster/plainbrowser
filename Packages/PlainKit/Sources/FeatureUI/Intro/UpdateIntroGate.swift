import BrowserCore
import Foundation
import os

/// Whether an update intro was seen, per id (docs/research/update-intro.md §2.2). The one reader
/// and writer of both keys. Every write is a monotonic merge (add an id, raise `Newest`), never a
/// remove or a lower value, so writers in any order give the same result. A writer names the
/// intro it marks; nothing marks "the current one" implicitly except onboarding, whose rule is
/// exactly that (§2.3).
///
/// Per device, in backups, never synced: `TestIsolation.defaults`, beside `IntroGate`.
public nonisolated enum UpdateIntroGate {
    /// Id to sequence of every intro seen here (`[String: Int]`).
    public static let seenKey = "PlainUpdateIntrosSeen"
    /// The highest sequence any build on this device declared as current (Int).
    public static let newestKey = "PlainUpdateIntroNewest"

    /// Seen: its id is in the dictionary, or a newer intro was current here once (a downgrade
    /// never revives a retired intro, seen or not).
    public static func isSeen(_ intro: UpdateIntro, defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        if seen(defaults)[intro.id] != nil { return true }
        return intro.sequence < defaults.integer(forKey: newestKey)
    }

    /// Records `intro` as seen, for good.
    public static func markSeen(_ intro: UpdateIntro, defaults: UserDefaults = TestIsolation.defaults) {
        var all = seen(defaults)
        if all[intro.id] == nil {
            all[intro.id] = intro.sequence
            defaults.set(all, forKey: seenKey)
        }
        raiseNewest(to: intro, defaults: defaults)
    }

    /// Once per launch after the first frame, whether the intro ships, shows or is deferred.
    public static func raiseNewest(to intro: UpdateIntro, defaults: UserDefaults = TestIsolation.defaults) {
        guard intro.sequence > defaults.integer(forKey: newestKey) else { return }
        defaults.set(intro.sequence, forKey: newestKey)
    }

    /// Onboarding finished or was skipped: the new user met the feature there (or chose not to),
    /// so the current intro is spent, whatever its ships flag says (§2.3).
    public static func onboardingFinished(defaults: UserDefaults = TestIsolation.defaults) {
        guard let current = UpdateIntros.current else { return }
        markSeen(current, defaults: defaults)
    }

    private static func seen(_ defaults: UserDefaults) -> [String: Int] {
        (defaults.dictionary(forKey: seenKey) as? [String: Int]) ?? [:]
    }

    /// An update intro showed in this process (`DefaultBrowserPrompts.showsEmptyTabCard` stays
    /// away, as after onboarding).
    public static var shownThisLaunch: Bool { shown.withLock { $0 } }
    static func markShownThisLaunch() { shown.withLock { $0 = true } }
    private static let shown = OSAllocatedUnfairLock(initialState: false)
}

/// What the launch arguments do to the update intro (update-intro.md §2.5). First match wins:
/// skip, due, show, respect seen, the isolation off-switch, then the defaults.
public nonisolated enum UpdateIntroOverride: Sendable, Equatable {
    /// A real launch: the keys and the intro's rules decide.
    case none
    /// Never: `-PlainSkipUpdateIntro` (any build), or an isolated test run.
    case off
    /// `-PlainUpdateIntroDue scripted|real` (isolated runs, Debug and Release): due whatever the
    /// keys say; `scripted` answers the check at once, `real` runs it.
    case due(scriptedCheck: Bool)
    /// `-PlainShowUpdateIntro` (Debug, isolated only): due whatever the keys say, the check
    /// answered `.show` at once.
    case show
    /// `-PlainRespectUpdateIntroSeen` (Debug, isolated only): the isolated run's own keys and the
    /// real check decide, as for a real user.
    case respectSeen

    public static let skipArgument = "-PlainSkipUpdateIntro"
    public static let dueArgument = "-PlainUpdateIntroDue"
    public static let showArgument = "-PlainShowUpdateIntro"
    public static let respectArgument = "-PlainRespectUpdateIntroSeen"

    public static func from(_ arguments: [String]) -> UpdateIntroOverride {
        if arguments.contains(skipArgument) { return .off }
        let isolated = TestIsolation.mode(for: arguments) != .off
        if isolated, let index = arguments.firstIndex(of: dueArgument), index + 1 < arguments.count {
            switch arguments[index + 1] {
            case "scripted": return .due(scriptedCheck: true)
            case "real": return .due(scriptedCheck: false)
            default: break
            }
        }
        #if DEBUG
        if isolated, arguments.contains(showArgument) { return .show }
        if isolated, arguments.contains(respectArgument) { return .respectSeen }
        #endif
        return isolated ? .off : .none
    }

    /// Due whatever the keys and the ships flag say (the forced arguments: tests and captures in
    /// any configuration).
    var forcesDue: Bool {
        switch self {
        case .due, .show: true
        case .none, .off, .respectSeen: false
        }
    }

    /// The check is a double answering `.show` at once.
    var scriptsCheck: Bool {
        switch self {
        case .due(let scripted): scripted
        case .show: true
        case .none, .off, .respectSeen: false
        }
    }
}
