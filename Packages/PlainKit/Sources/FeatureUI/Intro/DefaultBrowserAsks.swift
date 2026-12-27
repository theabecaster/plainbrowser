import BrowserCore
import Foundation
import os

/// When the default-browser reminder may show on this phone, by its dates alone (docs/decisions.md,
/// "The default-browser reminder really shows"). Whether Plain is the default is
/// `DefaultBrowserStatus`'s; the shell places what `DefaultBrowserPrompts.laterAsk()` says.
nonisolated struct DefaultBrowserAsks: Equatable, Sendable {
    /// How many asks have ended since Plain was last the default: the first wait is the shorter one.
    var ended = 0
    /// No ask before this (the start of a calendar day): the last one ended. Nil: none did.
    var notBefore: Date?
    /// On how many different days the ask of now was seen, and when it last was.
    var daysSeen = 0
    var seenAt: Date?

    /// User-defaults keys.
    static let endedKey = "PlainDefaultBrowserRemindersEnded"
    static let notBeforeKey = "PlainDefaultBrowserReminderNotBefore"
    static let daysSeenKey = "PlainDefaultBrowserAskDaysSeen"
    static let seenAtKey = "PlainDefaultBrowserAskSeenAt"
    /// What builds before the reminder kept, whose asks ended for good.
    static let olderKeys = [
        "PlainDefaultBrowserCardDismissed", "PlainDefaultBrowserAsksEnded", "PlainDefaultBrowserAskEndedAt",
        "PlainDefaultBrowserSwitchRounds", "PlainDefaultBrowserSwitchedAt",
    ]

    func mayShow(now: Date) -> Bool { notBefore.map { now >= $0 } ?? true }

    /// The start of the calendar day `days` after the one `date` falls on.
    static func day(_ days: Int, after date: Date, _ calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: days, to: day) ?? day.addingTimeInterval(TimeInterval(days) * 86_400)
    }

    private func wait(after date: Date, _ calendar: Calendar) -> Date {
        Self.day(ended == 1 ? FixedChoices.defaultBrowserSecondAskDays : FixedChoices.defaultBrowserAskEveryDays, after: date, calendar)
    }

    /// The ask is over: its close button, its trip to Settings, or its days. Twice (two windows) is once.
    mutating func end(at date: Date, calendar: Calendar = .current) {
        guard mayShow(now: date) else { return }
        ended += 1
        notBefore = wait(after: date, calendar)
        daysSeen = 0
        seenAt = nil
    }

    /// The ask was on screen: its day counts once, however many windows and times.
    mutating func noteSeen(now: Date, calendar: Calendar = .current) {
        guard mayShow(now: now) else { return }
        if let seenAt, calendar.isDate(seenAt, inSameDayAs: now) { return }
        daysSeen += 1
        seenAt = now
    }

    /// What time alone changes. An ask seen on its last day ends with that day. A date too far ahead
    /// (the clock was set back) starts its wait over, neither lost nor skipped.
    mutating func settle(now: Date, calendar: Calendar = .current) {
        if let notBefore { self.notBefore = min(notBefore, wait(after: now, calendar)) }
        if let seenAt, seenAt > now { self.seenAt = now }
        if daysSeen >= FixedChoices.defaultBrowserAskDaysSeen, let seenAt, !calendar.isDate(seenAt, inSameDayAs: now) {
            end(at: seenAt, calendar: calendar)
        }
    }

    // MARK: Kept

    /// One load or change at a time: the system's answer changes the asks off the main thread, and
    /// a day counted meanwhile must not write them back.
    private static let lock = OSAllocatedUnfairLock()

    /// What is kept, settled for `now`; written back only when that changed something.
    ///
    /// The first load of a build with the reminder starts everyone afresh: older builds ended their
    /// asks for good, or never showed one.
    static func load(now: Date = .now, defaults: UserDefaults, calendar: Calendar = .current) -> DefaultBrowserAsks {
        lock.withLockUnchecked { unlockedLoad(now: now, defaults: defaults, calendar: calendar) }
    }

    private static func unlockedLoad(now: Date, defaults: UserDefaults, calendar: Calendar) -> DefaultBrowserAsks {
        var asks = DefaultBrowserAsks()
        guard defaults.object(forKey: endedKey) != nil else {
            if olderKeys.contains(where: { defaults.object(forKey: $0) != nil }) {
                for key in olderKeys { defaults.removeObject(forKey: key) }
                DefaultBrowserStatus.startAfresh(now: now, defaults: defaults)
            }
            asks.save(to: defaults)
            return asks
        }
        asks.ended = defaults.integer(forKey: endedKey)
        asks.notBefore = defaults.object(forKey: notBeforeKey) as? Date
        asks.daysSeen = defaults.integer(forKey: daysSeenKey)
        asks.seenAt = defaults.object(forKey: seenAtKey) as? Date
        let kept = asks
        asks.settle(now: now, calendar: calendar)
        if asks != kept { asks.save(to: defaults) }
        return asks
    }

    /// Loads, changes and keeps the asks.
    static func update(
        now: Date = .now, defaults: UserDefaults, calendar: Calendar = .current, _ change: (inout DefaultBrowserAsks) -> Void
    ) {
        lock.withLockUnchecked {
            let kept = unlockedLoad(now: now, defaults: defaults, calendar: calendar)
            var asks = kept
            change(&asks)
            if asks != kept { asks.save(to: defaults) }
        }
    }

    private func save(to defaults: UserDefaults) {
        defaults.set(ended, forKey: Self.endedKey)
        defaults.set(notBefore, forKey: Self.notBeforeKey)
        defaults.set(daysSeen, forKey: Self.daysSeenKey)
        defaults.set(seenAt, forKey: Self.seenAtKey)
    }
}
