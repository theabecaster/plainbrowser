import Foundation

/// How often the taught swipe up has shown, and whether it is done for good: at most
/// `FixedChoices.switcherHintMaxShows` times in all, once per launch, never again once a swipe up
/// has opened the switcher (lead, 2026-12-11; docs/ui-motion.md, "The taught swipe up").
public struct SwitcherHintRecord: Equatable, Sendable {
    public private(set) var shows: Int
    public private(set) var isRetired: Bool

    public init(shows: Int = 0, isRetired: Bool = false) {
        self.shows = shows
        self.isRetired = isRetired || shows >= FixedChoices.switcherHintMaxShows
    }

    /// Whether it may show now, `shownThisLaunch` being whether it already did since launch.
    public func mayShow(shownThisLaunch: Bool) -> Bool {
        !isRetired && !shownThisLaunch && shows < FixedChoices.switcherHintMaxShows
    }

    /// It showed to its top: one of its few times used.
    public mutating func didShow() {
        shows += 1
        if shows >= FixedChoices.switcherHintMaxShows { isRetired = true }
    }

    /// A swipe up opened the switcher: the gesture is known, the hint never shows again.
    public mutating func swipeOpenedSwitcher() {
        isRetired = true
    }

    // MARK: Store

    static let showsKey = "switcherHint.shows"
    static let retiredKey = "switcherHint.retired"

    /// From `defaults` (`TestIsolation.defaults`: an isolated run never sees the owner's record).
    public static func load(from defaults: UserDefaults) -> SwitcherHintRecord {
        SwitcherHintRecord(shows: defaults.integer(forKey: showsKey), isRetired: defaults.bool(forKey: retiredKey))
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(shows, forKey: Self.showsKey)
        defaults.set(isRetired, forKey: Self.retiredKey)
    }
}
