import Foundation

// The lesson that the address can be pushed off its edge (docs/ui-motion.md, "The dip"): how often it comes,
// when, and the way the address goes. Plain values; the shell shows it.

/// How often it has shown on this device, and whether it is done for good: three times in all, and never again
/// once a push has hidden the controls. More's Hide Controls says nothing about knowing the push.
public struct FramelessTipRecord: Equatable, Sendable {
    public private(set) var shows: Int
    public private(set) var isRetired: Bool

    public init(shows: Int = 0, isRetired: Bool = false) {
        self.shows = shows
        self.isRetired = isRetired || shows >= FixedChoices.framelessTipShows
    }

    /// It was up long enough to be read.
    public mutating func didShow() {
        // Learned meanwhile, in this window or another.
        guard !isRetired else { return }
        self = FramelessTipRecord(shows: shows + 1, isRetired: isRetired)
    }

    public mutating func pushed() { isRetired = true }

    // MARK: Store

    static let showsKey = "framelessTip.shows"
    static let retiredKey = "framelessTip.retired"

    /// From `defaults` (`TestIsolation.defaults`: an isolated run never sees the owner's record).
    public static func load(from defaults: UserDefaults) -> FramelessTipRecord {
        FramelessTipRecord(shows: defaults.integer(forKey: showsKey), isRetired: defaults.bool(forKey: retiredKey))
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(shows, forKey: Self.showsKey)
        defaults.set(isRetired, forKey: Self.retiredKey)
    }
}

/// What this launch still has of it, for all windows: one showing that was read or closed, and a few tries at it.
public struct FramelessTipLaunch: Equatable, Sendable {
    private var tries = 0
    private var isShowing = false
    private var isUsed = false

    public init() {}

    public var mayShow: Bool { !isShowing && !isUsed && tries < FixedChoices.framelessTipTries }

    public mutating func begin() {
        tries += 1
        isShowing = true
    }

    /// It is gone after `seconds`. True: it could be read, and counts.
    public mutating func ended(after seconds: Double) -> Bool {
        isShowing = false
        guard seconds >= FixedChoices.framelessTipRead else { return false }
        isUsed = true
        return true
    }

    /// Its × was tapped: not again in this launch, however short it was up.
    public mutating func closed() { isUsed = true }
}

/// The screen as the lesson needs it.
public struct FramelessTipMoment: Equatable, Sendable {
    /// Nothing is in the way of hiding the controls (`FramelessRules.mayHide`), nor over the bar.
    public var mayHide = true
    public var isCovered = false
    /// The whole bar, at rest.
    public var hasWholeBar = true
    /// A finger, a scroll, a resize.
    public var isMoving = false
    /// A push has hidden the controls, in this window or another: nothing is left to teach.
    public var isLearned = false
    /// The taught swipe up goes first, waiting or playing.
    public var hasOtherLesson = false
    /// How far the page scrolls, in screens.
    public var screensToScroll = 1.0

    public init() {}

    /// Whether it may stand there: the page scrolls far enough to be alone with, and nothing else goes on.
    public var isRight: Bool {
        mayHide && !isCovered && hasWholeBar && !isLearned && !hasOtherLesson && screensToScroll > FixedChoices.framelessTipPage
    }

    public var isStill: Bool { isRight && !isMoving }
}

/// Whether the screen has been still long enough on one page.
public struct FramelessTipWait<Page: Equatable & Sendable>: Sendable {
    private var since: ContinuousClock.Instant?
    private var page: Page?

    public init() {}

    /// The still second runs. Until it is over the screen is looked at often.
    public var isRunning: Bool { since != nil }

    /// Something happened between two looks, a finger's tap: the second starts over.
    public mutating func interrupt() { since = nil; page = nil }

    /// `page`: the page on a still screen; nil while anything goes on.
    public mutating func look(_ page: Page?, at now: ContinuousClock.Instant = .now) -> Bool {
        if page == nil || page != self.page { since = page == nil ? nil : now }
        self.page = page
        return since.map { $0.duration(to: now) >= .seconds(FixedChoices.framelessTipRest) } ?? false
    }
}

/// The address dips toward its edge and springs back, twice: a push let go early, with no finger.
public enum FramelessDip {
    /// One dip's time, its way back and a pause included.
    static let round = 0.95
    private static let down = 0.32

    public static let duration = round * 2

    /// How far it is on its way at `time`, 0 to 1: off its rest and back into it with no speed, so nothing jumps.
    public static func share(at time: Double) -> Double {
        guard time > 0, time < duration else { return 0 }
        let time = time.truncatingRemainder(dividingBy: round)
        if time < down { return (1 - cos(.pi * time / down)) / 2 }
        // A spring let go at the bottom.
        let way = (time - down) * 14
        return (1 + way) * exp(-way)
    }
}
