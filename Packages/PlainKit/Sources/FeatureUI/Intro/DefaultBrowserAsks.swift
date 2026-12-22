import BrowserCore
import Foundation
import os

/// The two times Plain offers to be the default browser after the intro (docs/decisions.md, "Two
/// later asks for the default browser").
public nonisolated enum DefaultBrowserAsk: Sendable, Equatable {
    /// From the calendar day after the intro ended: a row in the empty search field over an empty
    /// regular tab, and the start screen's card when the field is closed.
    case first
    /// From `FixedChoices.defaultBrowserLastAskDays` calendar days after the first ended: the same
    /// row, only while Open Copied Link is on offer.
    case last
}

/// Where the later asks stand on this phone: dates and counts in, the ask that may show now out.
/// The one owner of that decision; the shell places what it says.
nonisolated struct DefaultBrowserAsks: Equatable, Sendable {
    /// How many later asks have ended (0, 1 or 2).
    var ended = 0
    /// When the last of them ended.
    var endedAt: Date?
    /// On how many different days the ask of now was seen, and when it last was.
    var daysSeen = 0
    var seenAt: Date?
    /// No ask ever again: the last one ended, or Plain was the default once.
    var isOver = false

    /// User-defaults keys. `overKey` is the one the start screen's card always used: before the
    /// asks it meant "closed" as well as "Plain is the default" (`load` tells them apart, once).
    static let overKey = "PlainDefaultBrowserCardDismissed"
    static let endedKey = "PlainDefaultBrowserAsksEnded"
    static let endedAtKey = "PlainDefaultBrowserAskEndedAt"
    static let daysSeenKey = "PlainDefaultBrowserAskDaysSeen"
    static let seenAtKey = "PlainDefaultBrowserAskSeenAt"

    /// The ask that may show now, or none. An intro with no date ended before Plain kept it: long ago.
    func ask(now: Date, introEndedAt: Date?, calendar: Calendar = .current) -> DefaultBrowserAsk? {
        guard !isOver else { return nil }
        // Neither on the day an intro asked: a setup update intro can come after the first ask ended.
        guard now >= Self.day(FixedChoices.defaultBrowserFirstAskDays, after: introEndedAt, calendar) else { return nil }
        switch ended {
        case 0: return .first
        case 1:
            let starts = Self.day(FixedChoices.defaultBrowserLastAskDays, after: endedAt, calendar)
            return now >= starts ? .last : nil
        default: return nil
        }
    }

    /// The start of the calendar day `days` after the one `date` falls on.
    private static func day(_ days: Int, after date: Date?, _ calendar: Calendar) -> Date {
        guard let date else { return .distantPast }
        let day = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: days, to: day) ?? day.addingTimeInterval(TimeInterval(days) * 86_400)
    }

    /// `ask` is over: its close button, its trip to Settings, or its days. Twice (two windows) is once.
    mutating func end(_ ask: DefaultBrowserAsk, at date: Date) {
        guard !isOver, ended == (ask == .first ? 0 : 1) else { return }
        ended += 1
        endedAt = date
        daysSeen = 0
        seenAt = nil
        isOver = ask == .last
    }

    /// `ask` was on screen: its day counts once, however many windows and times.
    mutating func noteSeen(_ ask: DefaultBrowserAsk, now: Date, calendar: Calendar = .current) {
        guard !isOver, ended == (ask == .first ? 0 : 1) else { return }
        if let seenAt, calendar.isDate(seenAt, inSameDayAs: now) { return }
        daysSeen += 1
        seenAt = now
    }

    /// What time alone changes. An ask seen on its last day ends with that day. A date in the
    /// future (the clock was set back) becomes now: its wait starts over, neither lost nor skipped.
    mutating func settle(now: Date, calendar: Calendar = .current) {
        if let endedAt, endedAt > now { self.endedAt = now }
        if let seenAt, seenAt > now { self.seenAt = now }
        if daysSeen >= FixedChoices.defaultBrowserAskDaysSeen, let seenAt, !calendar.isDate(seenAt, inSameDayAs: now) {
            end(ended == 0 ? .first : .last, at: seenAt)
        }
    }

    // MARK: Kept

    /// One load or change at a time: the system's answer retires the asks off the main thread, and
    /// a day counted meanwhile must not write them back.
    private static let lock = OSAllocatedUnfairLock()

    /// What is kept, settled for `now`; written back only when that changed something.
    ///
    /// The first load on a phone from before the asks reads the old flag: closed by hand (Plain not
    /// known to be the default) counts as the first ask, ended today.
    static func load(now: Date = .now, defaults: UserDefaults, calendar: Calendar = .current) -> DefaultBrowserAsks {
        lock.withLockUnchecked { unlockedLoad(now: now, defaults: defaults, calendar: calendar) }
    }

    private static func unlockedLoad(now: Date, defaults: UserDefaults, calendar: Calendar) -> DefaultBrowserAsks {
        var asks = DefaultBrowserAsks()
        asks.isOver = defaults.bool(forKey: overKey)
        if defaults.object(forKey: endedKey) == nil {
            if asks.isOver, DefaultBrowserStatus.cached(defaults: defaults) != true {
                asks.isOver = false
                asks.end(.first, at: now)
            }
            asks.save(to: defaults)
            return asks
        }
        asks.ended = defaults.integer(forKey: endedKey)
        asks.endedAt = defaults.object(forKey: endedAtKey) as? Date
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
        defaults.set(endedAt, forKey: Self.endedAtKey)
        defaults.set(daysSeen, forKey: Self.daysSeenKey)
        defaults.set(seenAt, forKey: Self.seenAtKey)
        defaults.set(isOver, forKey: Self.overKey)
    }
}
