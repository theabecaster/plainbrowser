import BrowserCore
import Foundation
import os
import PerfSignposts

/// Whether the first-run intro shows on this launch, and the flag that remembers it was seen.
/// Once seen, one defaults read is the only intro code on the launch path.
public nonisolated enum IntroGate {
    /// Also a launch argument (`-PlainIntroSeen YES`), which the perf and smoke tests pass, in
    /// Release too.
    public static let seenKey = "PlainIntroSeen"

    /// An isolated test run (`TestIsolation`) shows no intro, unless one of these Debug arguments is given:
    /// - `-PlainShowIntro`: show the intro even when it was seen.
    /// - `-PlainRespectIntroSeen`: the isolated run's own flag decides, as for a real user.
    public static func shouldShow(arguments: [String], defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        guard FixedChoices.introShownOnce else { return false }
        #if DEBUG
        if arguments.contains("-PlainShowIntro") { return true }
        if arguments.contains("-PlainRespectIntroSeen") { return !defaults.bool(forKey: seenKey) }
        #endif
        if TestIsolation.mode(for: arguments) != .off { return false }
        return !defaults.bool(forKey: seenKey)
    }

    /// User-defaults key: the setup step the person reached (`IntroModel.Step`'s raw value), while
    /// the intro is unfinished. Plain killed there comes back to it, not to the tour.
    public static let resumeStepKey = "PlainIntroResumeStep"
    /// User-defaults key: when the intro ended (`Date`), or an update intro last showed the
    /// default-browser page. The later asks count their days from it.
    public static let finishedAtKey = "PlainIntroFinishedAt"

    /// When the intro ended; nil when it ended before Plain kept the date. A date in the future (the
    /// clock was set back) becomes now, so the asks after it still come.
    static func finishedAt(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) -> Date? {
        guard let date = defaults.object(forKey: finishedAtKey) as? Date else { return nil }
        guard date > now else { return date }
        defaults.set(now, forKey: finishedAtKey)
        return now
    }

    /// An update intro made the default-browser offer: the later asks wait from it, as from the intro.
    static func noteDefaultPageShown(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(now, forKey: finishedAtKey)
    }

    public static func markSeen(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(true, forKey: seenKey)
        defaults.set(now, forKey: finishedAtKey)
        defaults.removeObject(forKey: resumeStepKey)
        seenThisLaunch.withLock { $0 = true }
    }

    /// The intro was finished or skipped in this process.
    public static var wasSeenThisLaunch: Bool { seenThisLaunch.withLock { $0 } }
    private static let seenThisLaunch = OSAllocatedUnfairLock(initialState: false)
}

/// What the intro taught on this phone, so a later one-time tip doesn't teach it again.
public nonisolated enum IntroTaught {
    /// User-defaults key: the summaries step showed "Pinch in on a page to summarize it."
    public static let pinchKey = "PlainIntroTaughtPinch"

    public static var pinchToSummarize: Bool { TestIsolation.defaults.bool(forKey: pinchKey) }

    public static func markPinch(defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(true, forKey: pinchKey)
    }
}

/// The intro's default-browser step and the later asks share one switch:
/// `FixedChoices.defaultBrowserPromptsEnabled`, plus a Debug launch argument to see them.
public nonisolated enum DefaultBrowserPrompts {
    /// Off in an isolated test run, and in a build without the entitlement (Plain Dev), which can't
    /// be chosen as the default. `-PlainForceDefaultBrowserPrompts` (Debug builds) shows both anyway.
    public static func isEnabled(
        arguments: [String] = ProcessInfo.processInfo.arguments, entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        #if DEBUG
        if arguments.contains("-PlainForceDefaultBrowserPrompts") || DefaultBrowserKept.from(arguments) != nil { return true }
        #endif
        guard entitled, TestIsolation.mode(for: arguments) == .off else { return false }
        return FixedChoices.defaultBrowserPromptsEnabled
    }

    public enum LaterAsk: Sendable, Equatable {
        case shows
        /// A build that can't be the default, or a test run.
        case off
        case isDefault
        /// The system has not answered yet, or a trip to Settings has no answer yet.
        case unanswered
        /// An intro made the same offer today.
        case introDay
        case ended(until: Date)
    }

    /// The later ask: a reminder that comes back while Plain is not the default (docs/decisions.md,
    /// "The default-browser reminder really shows"), and while the system refuses to say so.
    public static func laterAsk(
        now: Date = .now, arguments: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults = TestIsolation.defaults, calendar: Calendar = .current,
        entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> LaterAsk {
        guard isEnabled(arguments: arguments, entitled: entitled) else { return .off }
        // First: a phone from an older build starts afresh here, its status too.
        let asks = DefaultBrowserAsks.load(now: now, defaults: defaults, calendar: calendar)
        var standing = DefaultBrowserStatus.standing(now: now, defaults: defaults)
        #if DEBUG
        // The prompts' own tests: shown unless Plain is known to be the default.
        if arguments.contains("-PlainForceDefaultBrowserPrompts"), standing != .isDefault { standing = .notDefault }
        #endif
        switch standing {
        case .isDefault: return .isDefault
        case .unanswered: return .unanswered
        case .notDefault, .unknown: break
        }
        if let intro = IntroGate.finishedAt(now: now, defaults: defaults),
           now < DefaultBrowserAsks.day(FixedChoices.defaultBrowserFirstAskDays, after: intro, calendar) { return .introDay }
        if let notBefore = asks.notBefore, now < notBefore { return .ended(until: notBefore) }
        return .shows
    }

    /// What a window makes of the ask, for the log.
    public enum LaterAskPlace: Sendable { case row, card, openField, closedField, page, `private` }

    private static let log = Logger(subsystem: Signposts.subsystem, category: "default-browser")
    private static let lastLogged = OSAllocatedUnfairLock(initialState: "")

    /// Says in the system log why the ask shows or not, off the main thread, when that changed.
    /// Nothing personal: counts, days and states only.
    public static func logLaterAsk(place: LaterAskPlace, defaults: UserDefaults = TestIsolation.defaults) {
        nonisolated(unsafe) let defaults = defaults
        Task.detached(priority: .utility) {
            let line = "ask=\(laterAsk(defaults: defaults)) place=\(place) \(DefaultBrowserStatus.summary(defaults: defaults))"
            let isNew = lastLogged.withLock { last in
                defer { last = line }
                return last != line
            }
            if isNew { log.notice("\(line, privacy: .public)") }
        }
    }

    /// Plain Dev shows the step too, as a rehearsal (`WebBrowserEntitlement.isRehearsal`).
    public static func offersIntroStep(
        arguments: [String] = ProcessInfo.processInfo.arguments, defaults: UserDefaults = TestIsolation.defaults,
        entitled: Bool = WebBrowserEntitlement.isPresent, rehearsal: Bool = WebBrowserEntitlement.isRehearsal
    ) -> Bool {
        let rehearses = rehearsal && TestIsolation.mode(for: arguments) == .off && FixedChoices.defaultBrowserPromptsEnabled
        return (isEnabled(arguments: arguments, entitled: entitled) || rehearses)
            && DefaultBrowserStatus.cached(defaults: defaults) != true
    }

    /// Whether Settings has its Set as Default Browser row. The later ask's waits don't take it away.
    public static func showsSettingsRow(
        now: Date = .now, arguments: [String] = ProcessInfo.processInfo.arguments, defaults: UserDefaults = TestIsolation.defaults,
        entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        isEnabled(arguments: arguments, entitled: entitled) && DefaultBrowserStatus.standing(now: now, defaults: defaults) != .isDefault
    }

    /// Whether Plain asks the system if it is the default, when an answer is due
    /// (`DefaultBrowserStatus.isDue`). Never with `-PlainForceDefaultBrowserPrompts`: the prompts'
    /// own tests and screenshots show them whatever the simulator would answer.
    public static func asksSystem(
        arguments: [String] = ProcessInfo.processInfo.arguments, entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        #if DEBUG
        if arguments.contains("-PlainForceDefaultBrowserPrompts") { return false }
        #endif
        return isEnabled(arguments: arguments, entitled: entitled)
    }

    public static func endAsk(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) {
        DefaultBrowserAsks.update(now: now, defaults: defaults) { $0.end(at: now) }
        NotificationCenter.default.post(name: changed, object: nil)
    }

    public static func noteAskSeen(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) {
        DefaultBrowserAsks.update(now: now, defaults: defaults) { $0.noteSeen(now: now) }
    }

    /// Plain became the default: should another browser be picked later, the asks begin again.
    static func resetAsks(now: Date = .now, defaults: UserDefaults) {
        DefaultBrowserAsks.update(now: now, defaults: defaults) { $0 = DefaultBrowserAsks() }
    }

    /// Posted when an ask ended, or the system's answer or a link came in.
    public static let changed = Notification.Name("PlainDefaultBrowserPromptsChanged")
}

/// Whether Plain is the default browser, as the system last said (`UIApplication.isDefault(_:)`).
/// The system answers an app at most four times a year, then throws a rate-limit error with a
/// retry date, so Plain keeps the answer with its date and asks only while nothing is known, on
/// the return from Settings after an offer, or when the last answer is old (`isDue`). Never on
/// the launch path.
///
/// A web link from another app proves it for free: iOS sends those only to the default browser
/// (`recordLinkFromAnotherApp`). "Is the default" ends the later asks for as long as it holds;
/// when its proof is old and the system refuses to renew it, Plain no longer claims to know
/// (`standing`).
public nonisolated enum DefaultBrowserStatus {
    public enum Reading: Sendable, Equatable {
        case isDefault, notDefault
        /// Rate-limited, with the date Plain may ask again when the system gave one.
        case rateLimited(retry: Date?)
        /// Any other failure.
        case unavailable
    }

    /// User-defaults keys: the last answer (Bool), when it came, when Plain may ask again after a
    /// failure, and that an offer sent the user to Settings (ask on the way back).
    public static let isDefaultKey = "PlainDefaultBrowserIsDefault"
    public static let answeredAtKey = "PlainDefaultBrowserAnsweredAt"
    public static let retryAtKey = "PlainDefaultBrowserRetryAt"
    public static let askOnReturnKey = "PlainDefaultBrowserAskOnReturn"
    /// When the system gave its answers over the last year (`[Date]`): its budget.
    public static let answerDatesKey = "PlainDefaultBrowserAnswerDates"
    /// How many trips to Settings from the intro the system was, or will be, asked about (Int):
    /// a relaunch doesn't reset the limit.
    public static let introTripsKey = "PlainDefaultBrowserIntroTrips"
    /// How many scheduled checks in a row found Plain still the default (Int): after one, the next
    /// waits longer. A link doesn't reset it, or few links would spend the year's answers.
    static let quietChecksKey = "PlainDefaultBrowserQuietChecks"
    /// The span the system's budget of answers covers.
    static let budgetSpan: TimeInterval = 365 * 24 * 60 * 60

    public static func cached(defaults: UserDefaults = TestIsolation.defaults) -> Bool? {
        defaults.object(forKey: answeredAtKey) == nil ? nil : defaults.bool(forKey: isDefaultKey)
    }

    /// Never before a retry date or past the year's four answers. Otherwise when nothing is known,
    /// after an offer sent the user to Settings, or when the last answer is old and the year's
    /// answers leave room for the returns from Settings.
    public static func isDue(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        let hasTrip = defaults.object(forKey: askOnReturnKey) != nil
        guard mayAnswer(now: now, limit: hasTrip ? FixedChoices.defaultBrowserYearlyAnswers : belief(defaults).limit, defaults: defaults)
        else { return false }
        guard !hasTrip, let answered = defaults.object(forKey: answeredAtKey) as? Date else { return true }
        return isOld(answered, after: belief(defaults).lasts, now: now)
    }

    /// How long the last answer stands with no new proof, and how many of the year's answers may be
    /// spent on renewing it.
    private static func belief(_ defaults: UserDefaults) -> (lasts: TimeInterval, limit: Int) {
        switch cached(defaults: defaults) {
        case false?: (FixedChoices.defaultBrowserRecheckInterval, FixedChoices.defaultBrowserScheduledAnswers)
        case true? where defaults.integer(forKey: quietChecksKey) > 0:
            (FixedChoices.defaultBrowserQuietProofLasts, FixedChoices.defaultBrowserQuietAnswers)
        default: (FixedChoices.defaultBrowserProofLasts, FixedChoices.defaultBrowserYearlyAnswers)
        }
    }

    /// Neither before the system's retry date nor past `limit` answers in the last year.
    private static func mayAnswer(now: Date, limit: Int, defaults: UserDefaults) -> Bool {
        if let retry = defaults.object(forKey: retryAtKey) as? Date, now < retry { return false }
        return answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults).count < limit
    }

    private static func isOld(_ date: Date, after wait: TimeInterval, now: Date) -> Bool {
        now.timeIntervalSince(date) >= wait || isFromTheFuture(date, now: now)
    }

    enum Standing: Sendable, Equatable {
        case isDefault, notDefault
        /// Once believed, or never known, and the system refuses to say: an offer shows, since a refusal
        /// can last a year.
        case unknown
        /// Nothing known yet, or a trip to Settings whose answer the system refused: a link may
        /// still prove Plain within `FixedChoices.defaultBrowserProofLasts`.
        case unanswered
    }

    static func standing(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) -> Standing {
        let known = cached(defaults: defaults)
        let trip = awaitsRefusedAnswer(now: now, defaults: defaults) ? defaults.object(forKey: askOnReturnKey) as? Date : nil
        if known == false, trip == nil { return .notDefault }
        let (lasts, limit) = known == true ? belief(defaults)
            : (FixedChoices.defaultBrowserProofLasts, FixedChoices.defaultBrowserYearlyAnswers)
        let since = known == true ? defaults.object(forKey: answeredAtKey) as? Date
            : trip ?? IntroGate.finishedAt(now: now, defaults: defaults)
        // A refusal stands until a real answer, past its retry date too: between that date and the next
        // refusal the offers would otherwise leave, just as Plain opens.
        let isRefused = defaults.object(forKey: retryAtKey) != nil || !mayAnswer(now: now, limit: limit, defaults: defaults)
        guard since.map({ isOld($0, after: lasts, now: now) }) ?? true, isRefused else {
            return known == true ? .isDefault : .unanswered
        }
        return .unknown
    }

    /// An older build's phone meets the reminder: a refused trip to Settings holds nothing back any
    /// more, and an old proof is checked again after the short wait.
    static func startAfresh(now: Date, defaults: UserDefaults) {
        defaults.removeObject(forKey: quietChecksKey)
        if awaitsRefusedAnswer(now: now, defaults: defaults) { defaults.removeObject(forKey: askOnReturnKey) }
    }

    static func summary(now: Date = .now, defaults: UserDefaults) -> String {
        func days(_ key: String) -> String {
            (defaults.object(forKey: key) as? Date).map { "\(Int(now.timeIntervalSince($0) / 86_400))d" } ?? "never"
        }
        let known = cached(defaults: defaults).map { $0 ? "default" : "other" } ?? "nothing"
        let spent = answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults).count
        return "knows=\(known) since=\(days(answeredAtKey)) answers=\(spent) quietChecks=\(defaults.integer(forKey: quietChecksKey)) "
            + "retry=\(days(retryAtKey)) trip=\(days(askOnReturnKey)) intro=\(days(IntroGate.finishedAtKey)) "
            + "ended=\(defaults.integer(forKey: DefaultBrowserAsks.endedKey))"
    }

    /// More than an hour ahead: the clock was set back, and the date says nothing.
    private static func isFromTheFuture(_ date: Date, now: Date) -> Bool { date.timeIntervalSince(now) > 60 * 60 }

    /// A trip to Settings is still unanswered because the system refused or failed, or the year's
    /// answers are used up.
    static func awaitsRefusedAnswer(now: Date, defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: askOnReturnKey) != nil else { return false }
        return defaults.object(forKey: retryAtKey) != nil
            || answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults).count >= FixedChoices.defaultBrowserYearlyAnswers
    }

    /// The system's true or false answers since `start`. A build from before the count kept only
    /// the last answer's date: that one counts.
    static func answers(since start: Date, defaults: UserDefaults) -> [Date] {
        let dates = defaults.array(forKey: answerDatesKey) as? [Date]
            ?? (defaults.object(forKey: answeredAtKey) as? Date).map { [$0] } ?? []
        return dates.filter { $0 >= start }
    }

    /// Counts one of the system's answers against its yearly budget, dropping those past it.
    static func noteSystemAnswer(now: Date, defaults: UserDefaults) {
        defaults.set(answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults) + [now], forKey: answerDatesKey)
    }

    /// A web link another app opened in Plain: iOS opens those only in the default browser, so Plain
    /// is the default, known without spending one of the system's answers. Returns whether anything
    /// but the date changed.
    ///
    /// Only for links the system routed: a cold launch's `urlContexts` and
    /// `scene(_:openURLContexts:)`. Not Plain's own scheme, not a page continued by Handoff (it
    /// reaches Plain whatever the default is), and not on a Mac, where any app can be handed a link.
    @discardableResult
    public static func recordLinkFromAnotherApp(
        _ urls: [URL], now: Date = .now, arguments: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults = TestIsolation.defaults, entitled: Bool = WebBrowserEntitlement.isPresent,
        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac
    ) -> Bool {
        let webLink = urls.contains { url in url.scheme.map { ["http", "https"].contains($0.lowercased()) } ?? false }
        guard webLink, !onMac, DefaultBrowserPrompts.isEnabled(arguments: arguments, entitled: entitled) else { return false }
        let isNews = answerLock.withLockUnchecked { keepLink(now: now, defaults: defaults) }
        if isNews { NotificationCenter.default.post(name: DefaultBrowserPrompts.changed, object: nil) }
        return isNews
    }

    /// A link on the main thread and the system's older answer, off it, never write over each other.
    /// Taken before the asks' own lock.
    private static let answerLock = OSAllocatedUnfairLock()

    private static func keepLink(now: Date, defaults: UserDefaults) -> Bool {
        // Kept before the date below replaces the one an older build counted by.
        if defaults.object(forKey: answerDatesKey) == nil {
            defaults.set(answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults), forKey: answerDatesKey)
        }
        // News where an offer may be in sight: the last proof was too old to rule one out.
        let answered = defaults.object(forKey: answeredAtKey) as? Date
        let known = cached(defaults: defaults) == true && answered.map { !isOld($0, after: belief(defaults).lasts, now: now) } == true
        if cached(defaults: defaults) != true {
            defaults.removeObject(forKey: quietChecksKey)
            DefaultBrowserPrompts.resetAsks(now: now, defaults: defaults)
        }
        // The system's retry date stands; one that has passed is no refusal of the next check.
        if let retry = defaults.object(forKey: retryAtKey) as? Date, now >= retry { defaults.removeObject(forKey: retryAtKey) }
        keep(isDefault: true, now: now, askedAt: nil, defaults: defaults)
        return !known
    }

    /// An offer opened Settings: ask again when Plain comes back. Kept as the time it was asked
    /// for, so an answer read before then doesn't count as the one on the return.
    public static func markAskOnReturn(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(now, forKey: askOnReturnKey)
    }

    public struct Trip: Sendable, Equatable {
        /// When it began, which names it (`askOnReturnKey` holds it until its answer is in); nil:
        /// past the limit, the system isn't asked.
        let asked: Date?
        /// This tap started it; false: a trip already awaited, tapped again.
        let isNew: Bool
        /// The same trip as one still awaited: Settings not opening again takes nothing from it.
        public var isRepeat: Bool { asked != nil && !isNew }
    }

    public enum TripAnswer: Sendable, Equatable {
        case isDefault, notDefault
        /// Not asked, rate-limited or failed: nothing is known.
        case unknown
    }

    /// The trip still unanswered: Plain was killed while the person was in Settings.
    static func pendingTrip(defaults: UserDefaults = TestIsolation.defaults) -> Trip? {
        (defaults.object(forKey: askOnReturnKey) as? Date).map { Trip(asked: $0, isNew: false) }
    }

    /// The intro is about to open Settings. A second tap before the first trip is asked about is the
    /// same trip again and costs no other answer.
    public static func beginIntroTrip(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) -> Trip {
        if let awaited = pendingTrip(defaults: defaults), !inFlight.withLock({ $0.busy }) { return awaited }
        let trips = defaults.integer(forKey: introTripsKey)
        guard trips < FixedChoices.defaultBrowserIntroTrips,
              answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults).count < FixedChoices.defaultBrowserIntroAnswers
        else { return Trip(asked: nil, isNew: false) }
        defaults.set(trips + 1, forKey: introTripsKey)
        markAskOnReturn(now: now, defaults: defaults)
        return Trip(asked: now, isNew: true)
    }

    /// A later ask is about to open Settings: as `beginIntroTrip`, with no count against the intro's
    /// limit. With the year's answers used up Settings opens all the same, and the system is not
    /// asked.
    static func beginAskTrip(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) -> Trip {
        if let awaited = pendingTrip(defaults: defaults), !inFlight.withLock({ $0.busy }) { return awaited }
        guard answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults).count
                < FixedChoices.defaultBrowserYearlyAnswers else { return Trip(asked: nil, isNew: false) }
        markAskOnReturn(now: now, defaults: defaults)
        return Trip(asked: now, isNew: true)
    }

    /// Settings did not open: the trip never was (unless a later one took its place, or it was
    /// already awaited).
    public static func cancelIntroTrip(_ trip: Trip, defaults: UserDefaults = TestIsolation.defaults) {
        guard let asked = trip.asked, trip.isNew, cancelAskOnReturn(asked, defaults: defaults) else { return }
        defaults.set(max(0, defaults.integer(forKey: introTripsKey) - 1), forKey: introTripsKey)
    }

    /// Forgets the ask made at `asked`, unless a later one took its place. Returns whether it did.
    @discardableResult
    static func cancelAskOnReturn(_ asked: Date, defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        guard defaults.object(forKey: askOnReturnKey) as? Date == asked else { return false }
        defaults.removeObject(forKey: askOnReturnKey)
        return true
    }

    /// The system said Plain is the default to a read asked for by `trip`, or by a later one.
    static func proves(_ trip: Trip, defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        guard let asked = trip.asked, defaults.object(forKey: askOnReturnKey) == nil, cached(defaults: defaults) == true,
              let answered = defaults.object(forKey: answeredAtKey) as? Date else { return false }
        return answered >= asked
    }

    /// The answer to `trip`, asked once whoever comes first: another asker's read is waited for. A
    /// read from before the trip does not answer it, so it is let end and the system asked again.
    public static func answer(
        to trip: Trip, asking: Bool, now: @escaping @Sendable () -> Date = { .now },
        defaults: UserDefaults = TestIsolation.defaults, read: @escaping @Sendable () -> Reading
    ) async -> TripAnswer {
        guard let asked = trip.asked else { return .unknown }
        for _ in 0..<3 {
            guard defaults.object(forKey: askOnReturnKey) as? Date == asked else { break }
            if !(await refreshIfDue(asking: asking, now: now, defaults: defaults, read: read)) { await readEnded() }
        }
        // Still there, the ask is another window's trip or was not answered: it says nothing about this
        // one.
        guard defaults.object(forKey: askOnReturnKey) == nil,
              let answered = defaults.object(forKey: answeredAtKey) as? Date, answered >= asked else { return .unknown }
        return cached(defaults: defaults) == true ? .isDefault : .notDefault
    }

    /// Keeps what the system said. Returns true when Plain is the default. A failure keeps the last answer and waits for the retry date (or a fixed while).
    /// `askedAt`: when the read started; a return from Settings asked for after it still stands.
    @discardableResult
    public static func record(
        _ reading: Reading, now: Date = .now, askedAt: Date? = nil, defaults: UserDefaults = TestIsolation.defaults
    ) -> Bool {
        switch reading {
        case .isDefault, .notDefault:
            keep(isDefault: reading == .isDefault, now: now, askedAt: askedAt, defaults: defaults)
            defaults.removeObject(forKey: retryAtKey)
            return reading == .isDefault
        case .rateLimited(let retry):
            defaults.set(retry ?? now.addingTimeInterval(FixedChoices.defaultBrowserRetryFallback), forKey: retryAtKey)
        case .unavailable:
            defaults.set(now.addingTimeInterval(FixedChoices.defaultBrowserRetryFallback), forKey: retryAtKey)
        }
        return false
    }

    /// A trip to Settings begun by `askedAt` has its answer.
    private static func keep(isDefault: Bool, now: Date, askedAt: Date?, defaults: UserDefaults) {
        defaults.set(isDefault, forKey: isDefaultKey)
        defaults.set(now, forKey: answeredAtKey)
        let returnAsked = defaults.object(forKey: askOnReturnKey) as? Date
        if let returnAsked, returnAsked <= (askedAt ?? now) || isFromTheFuture(returnAsked, now: now) {
            defaults.removeObject(forKey: askOnReturnKey)
        }
    }

    /// Asks the system when `asking` and an answer is due, records it, then posts
    /// `DefaultBrowserPrompts.changed`. One call at a time across windows; `read` runs off the main
    /// thread. Returns whether it asked.
    @discardableResult
    public static func refreshIfDue(
        asking: Bool, now: @escaping @Sendable () -> Date = { .now }, defaults: UserDefaults = TestIsolation.defaults,
        read: @escaping @Sendable () -> Reading
    ) async -> Bool {
        guard asking else { return false }
        // A phone from an older build starts afresh first.
        _ = DefaultBrowserAsks.load(now: now(), defaults: defaults)
        // Claimed before the due check, and released only after the answer is kept: a second
        // window never reads a stale "due" and asks again.
        let claimed = inFlight.withLock { flight in
            defer { flight.busy = true }
            return !flight.busy
        }
        guard claimed else { return false }
        defer {
            let waiting = inFlight.withLock { flight in
                defer { flight = Flight() }
                return flight.waiting
            }
            for waiter in waiting { waiter.resume() }
        }
        let askedAt = now()
        guard isDue(now: askedAt, defaults: defaults) else { return false }
        let answeredBefore = defaults.object(forKey: answeredAtKey) as? Date
        let wasDefault = cached(defaults: defaults) == true
        let isTrip = defaults.object(forKey: askOnReturnKey) != nil
        let reading = await Task.detached(priority: .utility) { read() }.value
        let isAnswer = reading == .isDefault || reading == .notDefault
        let answeredNow = now()
        answerLock.withLockUnchecked {
            if isAnswer { noteSystemAnswer(now: answeredNow, defaults: defaults) }
            // A web link proved "is the default" while the system was asked: that answer is newer. A
            // refusal's retry date still counts.
            let isOutdated = defaults.object(forKey: answeredAtKey) as? Date != answeredBefore
            if isOutdated, isAnswer { return }
            keepReading(reading, now: answeredNow, askedAt: askedAt, wasDefault: wasDefault, isTrip: isTrip, defaults: defaults)
        }
        await postChanged()
        return true
    }

    private static func keepReading(
        _ reading: Reading, now: Date, askedAt: Date, wasDefault: Bool, isTrip: Bool, defaults: UserDefaults
    ) {
        let isDefault = record(reading, now: now, askedAt: askedAt, defaults: defaults)
        if isDefault {
            defaults.set(wasDefault && !isTrip ? defaults.integer(forKey: quietChecksKey) + 1 : 0, forKey: quietChecksKey)
            if !wasDefault { DefaultBrowserPrompts.resetAsks(now: now, defaults: defaults) }
        } else if reading == .notDefault {
            defaults.removeObject(forKey: quietChecksKey)
        }
    }

    private static func postChanged() async {
        await MainActor.run { NotificationCenter.default.post(name: DefaultBrowserPrompts.changed, object: nil) }
    }

    private static func readEnded() async {
        await withCheckedContinuation { continuation in
            let waits = inFlight.withLock { flight in
                if flight.busy { flight.waiting.append(continuation) }
                return flight.busy
            }
            if !waits { continuation.resume() }
        }
    }

    /// The one read under way, and who waits for its answer to be kept.
    private struct Flight {
        var busy = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private static let inFlight = OSAllocatedUnfairLock(initialState: Flight())
}
