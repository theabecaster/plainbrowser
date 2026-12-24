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

/// The screen at the taught swipe up's one moment, and whether it may start then (lead,
/// 2026-12-11; docs/ui-motion.md, "The taught swipe up"). It never waits for a better moment:
/// anything here that is not so skips it, and the next tab the person opens is the next try.
public struct SwitcherHintMoment: Equatable, Sendable {
    /// Why it skipped. The first that applies, in the order below.
    public enum Skip: String, Sendable {
        /// Reduce Motion or VoiceOver.
        case settings
        /// Another page or tab is on screen than the one the person opened the tab from.
        case navigated
        /// A finger is on the screen.
        case finger
        /// The page is being dragged or gliding.
        case scrolling
        /// A sheet, a menu, the keyboard or the switcher is up.
        case covered
        /// The bar is not expanded and still, or the swipe up from it is not on.
        case bar
        /// The page has not finished loading.
        case loading
    }

    public var quietSettings = false
    public var samePage = true
    public var fingerDown = false
    public var scrolling = false
    public var covered = false
    public var barAtRest = true
    public var pageLoaded = true

    public init(
        quietSettings: Bool = false, samePage: Bool = true, fingerDown: Bool = false, scrolling: Bool = false,
        covered: Bool = false, barAtRest: Bool = true, pageLoaded: Bool = true
    ) {
        self.quietSettings = quietSettings
        self.samePage = samePage
        self.fingerDown = fingerDown
        self.scrolling = scrolling
        self.covered = covered
        self.barAtRest = barAtRest
        self.pageLoaded = pageLoaded
    }

    /// Nil: it starts now.
    public var skip: Skip? {
        if quietSettings { return .settings }
        if !samePage { return .navigated }
        if fingerDown { return .finger }
        if scrolling { return .scrolling }
        if covered { return .covered }
        if !barAtRest { return .bar }
        if !pageLoaded { return .loading }
        return nil
    }
}
