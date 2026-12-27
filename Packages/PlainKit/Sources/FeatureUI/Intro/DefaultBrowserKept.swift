#if DEBUG
import BrowserCore
import Foundation

/// `-PlainDefaultBrowserKept believed|closed` (Debug, isolated runs only): the launch finds what a
/// build before the reminder left on a phone where Safari is the default, and the real rules decide
/// (docs/decisions.md, "The default-browser reminder really shows"). The package tests use the same.
public nonisolated enum DefaultBrowserKept: String, CaseIterable, Sendable {
    /// "Is the default" since 12 days, the year's four answers spent.
    case believed
    /// "Not the default", both of the old asks closed for good.
    case closed

    static func from(_ arguments: [String]) -> DefaultBrowserKept? {
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainDefaultBrowserKept"),
              index + 1 < arguments.count else { return nil }
        return DefaultBrowserKept(rawValue: arguments[index + 1])
    }

    /// Called as the first window connects, before anything reads the values. Once per launch.
    @MainActor public static func putInPlace() { _ = isInPlace }
    @MainActor private static let isInPlace: Void = {
        from(ProcessInfo.processInfo.arguments)?.put(in: TestIsolation.defaults)
    }()

    public func put(in defaults: UserDefaults, now: Date = .now) {
        func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        UpdateIntroGate.onboardingFinished(defaults: defaults)
        defaults.set(true, forKey: IntroGate.seenKey)
        defaults.set(ago(40), forKey: IntroGate.finishedAtKey)
        defaults.set(self == .believed, forKey: DefaultBrowserStatus.isDefaultKey)
        defaults.set(ago(12), forKey: DefaultBrowserStatus.answeredAtKey)
        defaults.set([ago(40), ago(39), ago(20), ago(12)], forKey: DefaultBrowserStatus.answerDatesKey)
        defaults.set(true, forKey: "PlainDefaultBrowserCardDismissed")
        defaults.set(self == .closed ? 2 : 1, forKey: "PlainDefaultBrowserAsksEnded")
        defaults.set(ago(15), forKey: "PlainDefaultBrowserAskEndedAt")
    }
}
#endif
