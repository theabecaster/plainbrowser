import BrowserCore
import Foundation
import os

/// Whether the first-run intro shows on this launch, and the flag that remembers it was seen.
///
/// The app reads `shouldShow` once as its scene connects. After the intro was seen that is the
/// only intro code on the launch path: one defaults read, and none of the intro's views or layers
/// are made.
public nonisolated enum IntroGate {
    /// The user-defaults key. Also a launch argument (`-PlainIntroSeen YES`), which the argument
    /// domain turns into the same value: the perf and smoke tests pass it, in Release too.
    public static let seenKey = "PlainIntroSeen"

    /// An isolated test run (`TestIsolation`: `-PlainInMemoryStore`, `-PlainTestStore`, any build)
    /// shows no intro, unless one of these Debug arguments is also given:
    /// - `-PlainShowIntro`: show the intro even when it was seen (screenshots, the intro's UI test).
    /// - `-PlainRespectIntroSeen`: the isolated run's own flag decides, as for a real user (the
    ///   intro's test of "seen" across a relaunch).
    public static func shouldShow(arguments: [String], defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        guard FixedChoices.introShownOnce else { return false }
        #if DEBUG
        if arguments.contains("-PlainShowIntro") { return true }
        if arguments.contains("-PlainRespectIntroSeen") { return !defaults.bool(forKey: seenKey) }
        #endif
        if TestIsolation.mode(for: arguments) != .off { return false }
        return !defaults.bool(forKey: seenKey)
    }

    /// Records that the intro was finished or skipped, so it never shows again.
    public static func markSeen(defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(true, forKey: seenKey)
        seenThisLaunch.withLock { $0 = true }
    }

    /// The intro was finished or skipped in this process: the launch the user just met Plain in.
    public static var wasSeenThisLaunch: Bool { seenThisLaunch.withLock { $0 } }
    private static let seenThisLaunch = OSAllocatedUnfairLock(initialState: false)
}

/// What the intro taught on this phone, so a later one-time tip doesn't teach it again
/// (the shell's `FeatureTips`).
public nonisolated enum IntroTaught {
    /// User-defaults key: the summaries step showed "Pinch in on a page to summarize it."
    public static let pinchKey = "PlainIntroTaughtPinch"

    public static var pinchToSummarize: Bool { TestIsolation.defaults.bool(forKey: pinchKey) }

    public static func markPinch(defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(true, forKey: pinchKey)
    }
}

/// The intro's default-browser step and the empty-tab card share one switch:
/// `FixedChoices.defaultBrowserPromptsEnabled`, plus a Debug launch argument to see them.
public nonisolated enum DefaultBrowserPrompts {
    /// User-defaults key: the empty-tab card was dismissed, so it stays away.
    public static let cardDismissedKey = "PlainDefaultBrowserCardDismissed"

    /// Off in an isolated test run (`TestIsolation`, the UI and perf tests), as the intro is, so
    /// their empty tabs have no card, and in a build without the entitlement (Plain Dev), which
    /// can't be chosen as the default. `-PlainForceDefaultBrowserPrompts` (Debug builds) shows
    /// both anyway: the prompts' own tests and screenshots.
    public static func isEnabled(
        arguments: [String] = ProcessInfo.processInfo.arguments, entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        #if DEBUG
        if arguments.contains("-PlainForceDefaultBrowserPrompts") { return true }
        #endif
        guard entitled, TestIsolation.mode(for: arguments) == .off else { return false }
        return FixedChoices.defaultBrowserPromptsEnabled
    }

    /// Whether the empty start screen should show the card: prompts on, not dismissed before,
    /// and not in the launch that showed the intro, whose last step was the same offer (two
    /// default-browser prompts back to back).
    public static func showsEmptyTabCard(
        arguments: [String] = ProcessInfo.processInfo.arguments, defaults: UserDefaults = TestIsolation.defaults,
        introSeenThisLaunch: Bool = IntroGate.wasSeenThisLaunch, entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        isEnabled(arguments: arguments, entitled: entitled) && !introSeenThisLaunch && !defaults.bool(forKey: cardDismissedKey)
    }

    /// Remembers the card was closed, and tells every window's start screen.
    public static func dismissEmptyTabCard(defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(true, forKey: cardDismissedKey)
        NotificationCenter.default.post(name: cardDismissed, object: nil)
    }

    /// Posted when the card was closed.
    public static let cardDismissed = Notification.Name("PlainDefaultBrowserCardDismissed")
}
