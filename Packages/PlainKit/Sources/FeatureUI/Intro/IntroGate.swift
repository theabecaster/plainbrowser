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

    /// Whether the empty start screen should show the card: prompts on, not closed (or retired
    /// because Plain is the default) before, not in the launch that showed the intro, whose last
    /// step was the same offer (two default-browser prompts back to back), and only once the
    /// system said Plain is not the default (`DefaultBrowserStatus`). Before the first answer, or
    /// when the only reads failed, the card waits: a phone where Plain already is the default never
    /// sees it.
    public static func showsEmptyTabCard(
        arguments: [String] = ProcessInfo.processInfo.arguments, defaults: UserDefaults = TestIsolation.defaults,
        introSeenThisLaunch: Bool = IntroGate.wasSeenThisLaunch || UpdateIntroGate.shownThisLaunch, entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        guard isEnabled(arguments: arguments, entitled: entitled), !introSeenThisLaunch,
              !defaults.bool(forKey: cardDismissedKey) else { return false }
        // `-PlainForceDefaultBrowserPrompts` asks nothing and shows the card anyway.
        guard asksSystem(arguments: arguments, defaults: defaults, entitled: entitled) else { return true }
        return DefaultBrowserStatus.cached(defaults: defaults) == false
    }

    /// Whether the intro has its default-browser step: prompts on, and Plain not known to be the
    /// default already.
    public static func offersIntroStep(
        arguments: [String] = ProcessInfo.processInfo.arguments, defaults: UserDefaults = TestIsolation.defaults,
        entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        isEnabled(arguments: arguments, entitled: entitled) && DefaultBrowserStatus.cached(defaults: defaults) != true
    }

    /// Whether Plain asks the system if it is the default: only while an offer could still show
    /// (prompts on, the card neither closed nor retired). Never with
    /// `-PlainForceDefaultBrowserPrompts`: the prompts' own tests and screenshots show them
    /// whatever the simulator would answer.
    public static func asksSystem(
        arguments: [String] = ProcessInfo.processInfo.arguments, defaults: UserDefaults = TestIsolation.defaults,
        entitled: Bool = WebBrowserEntitlement.isPresent
    ) -> Bool {
        #if DEBUG
        if arguments.contains("-PlainForceDefaultBrowserPrompts") { return false }
        #endif
        return isEnabled(arguments: arguments, entitled: entitled) && !defaults.bool(forKey: cardDismissedKey)
    }

    /// Remembers the card was closed (or retired: Plain is the default), and tells every window's
    /// start screen.
    public static func dismissEmptyTabCard(defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(true, forKey: cardDismissedKey)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// Posted when the card was closed or retired, or the system's answer came in: every window's
    /// start screen reads `showsEmptyTabCard()` again, and the intro `offersIntroStep()`.
    public static let changed = Notification.Name("PlainDefaultBrowserPromptsChanged")
}

/// Whether Plain is the default browser, as the system last said (`UIApplication.isDefault(_:)`,
/// iOS 18.2+). The system answers an app at most four times a year, then throws a rate-limit
/// error with a retry date (docs/research/notes.md), so Plain asks sparingly and keeps the answer
/// with its date: once while nothing is known, on the return from Settings after an offer sent the
/// user there, and when the last answer is `FixedChoices.defaultBrowserRecheckInterval` old while
/// the year's answers leave room for the returns (`FixedChoices.defaultBrowserScheduledAnswers`).
/// Never on the launch path, and the call itself runs off the main thread.
///
/// A web link from another app is the same answer for free: iOS sends those only to the default
/// browser (`recordLinkFromAnotherApp`).
///
/// "Is the default" retires the card for good, as closing it does, so someone who later picks
/// another browser is not asked again. While rate-limited (or after any other failure) the last
/// answer stands; with none, no offer shows.
public nonisolated enum DefaultBrowserStatus {
    /// What one call to the system gave.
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
    /// When the system gave its true or false answers over the last year (`[Date]`): its budget.
    public static let answerDatesKey = "PlainDefaultBrowserAnswerDates"
    /// The span the system's budget of answers covers.
    static let budgetSpan: TimeInterval = 365 * 24 * 60 * 60

    /// The last answer; nil before the first.
    public static func cached(defaults: UserDefaults = TestIsolation.defaults) -> Bool? {
        defaults.object(forKey: answeredAtKey) == nil ? nil : defaults.bool(forKey: isDefaultKey)
    }

    /// Whether to ask now: never before a retry date; otherwise when nothing is known, after an
    /// offer sent the user to Settings, or when the last answer is old and fewer than
    /// `FixedChoices.defaultBrowserScheduledAnswers` answers came in the last year, so the
    /// scheduled asks never spend the ones the return from Settings needs.
    public static func isDue(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) -> Bool {
        if let retry = defaults.object(forKey: retryAtKey) as? Date, now < retry { return false }
        if defaults.object(forKey: askOnReturnKey) != nil { return true }
        guard let answered = defaults.object(forKey: answeredAtKey) as? Date else { return true }
        guard now.timeIntervalSince(answered) >= FixedChoices.defaultBrowserRecheckInterval else { return false }
        return answers(since: now.addingTimeInterval(-budgetSpan), defaults: defaults).count
            < FixedChoices.defaultBrowserScheduledAnswers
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

    /// A web link (http or https) another app opened in Plain: iOS opens those only in the default
    /// browser ("The system invokes the default web browser in iOS whenever the user opens an HTTP
    /// or HTTPS link", Apple, "Preparing your app to be the default web browser"), so Plain is the
    /// default, known without spending one of the system's answers. Records it and retires the
    /// card, as the system's "is the default" does. Returns whether anything changed.
    ///
    /// Only links the system routed: a cold launch's `urlContexts` and `scene(_:openURLContexts:)`.
    /// Not Plain's own scheme (widgets, App Intents, the share sheet, Passport links), and not a
    /// web page continued from another device: Plain advertises its own pages for Handoff, so one
    /// reaches Plain whatever the default is. Not on a Mac, where any app can be handed a link.
    /// Only while the prompts are on (`isEnabled`: off in test runs unless forced).
    @discardableResult
    public static func recordLinkFromAnotherApp(
        _ urls: [URL], now: Date = .now, arguments: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults = TestIsolation.defaults, entitled: Bool = WebBrowserEntitlement.isPresent,
        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac
    ) -> Bool {
        let webLink = urls.contains { url in url.scheme.map { ["http", "https"].contains($0.lowercased()) } ?? false }
        guard webLink, !onMac, DefaultBrowserPrompts.isEnabled(arguments: arguments, entitled: entitled) else { return false }
        let known = cached(defaults: defaults) == true && defaults.bool(forKey: DefaultBrowserPrompts.cardDismissedKey)
        guard !known else { return false }
        record(.isDefault, now: now, defaults: defaults)
        DefaultBrowserPrompts.dismissEmptyTabCard(defaults: defaults)
        return true
    }

    /// An offer opened Settings: ask again when Plain comes back. Kept as the time it was asked
    /// for, so an answer read before then doesn't count as the one on the return.
    public static func markAskOnReturn(now: Date = .now, defaults: UserDefaults = TestIsolation.defaults) {
        defaults.set(now, forKey: askOnReturnKey)
    }

    /// Keeps what the system said. Returns true when Plain is the default (the caller retires the
    /// card). A failure keeps the last answer and waits for the retry date (or a fixed while).
    /// `askedAt`: when the read started; a return from Settings asked for after it still stands.
    @discardableResult
    public static func record(
        _ reading: Reading, now: Date = .now, askedAt: Date? = nil, defaults: UserDefaults = TestIsolation.defaults
    ) -> Bool {
        switch reading {
        case .isDefault, .notDefault:
            defaults.set(reading == .isDefault, forKey: isDefaultKey)
            defaults.set(now, forKey: answeredAtKey)
            defaults.removeObject(forKey: retryAtKey)
            let returnAsked = defaults.object(forKey: askOnReturnKey) as? Date
            if let returnAsked, returnAsked <= (askedAt ?? now) { defaults.removeObject(forKey: askOnReturnKey) }
            return reading == .isDefault
        case .rateLimited(let retry):
            defaults.set(retry ?? now.addingTimeInterval(FixedChoices.defaultBrowserRetryFallback), forKey: retryAtKey)
        case .unavailable:
            defaults.set(now.addingTimeInterval(FixedChoices.defaultBrowserRetryFallback), forKey: retryAtKey)
        }
        return false
    }

    /// Asks the system when `asking` (an offer can still show) and an answer is due, records it,
    /// and retires the card when Plain is the default; then posts `DefaultBrowserPrompts.changed`.
    /// One call at a time across windows. `read` is the system call (tests inject it); it runs on
    /// a utility-priority task, off the main thread. Returns whether it asked.
    @discardableResult
    public static func refreshIfDue(
        asking: Bool, now: @escaping @Sendable () -> Date = { .now }, defaults: UserDefaults = TestIsolation.defaults,
        read: @escaping @Sendable () -> Reading
    ) async -> Bool {
        guard asking else { return false }
        // Claimed before the due check, and released only after the answer is kept: a second
        // window never reads a stale "due" and asks again.
        let claimed = inFlight.withLock { busy in
            defer { busy = true }
            return !busy
        }
        guard claimed else { return false }
        defer { inFlight.withLock { $0 = false } }
        let askedAt = now()
        guard isDue(now: askedAt, defaults: defaults) else { return false }
        let reading = await Task.detached(priority: .utility) { read() }.value
        if reading == .isDefault || reading == .notDefault { noteSystemAnswer(now: now(), defaults: defaults) }
        // A web link proved "is the default" while the system was asked: that answer is newer.
        if let answered = defaults.object(forKey: answeredAtKey) as? Date, answered > askedAt {
            NotificationCenter.default.post(name: DefaultBrowserPrompts.changed, object: nil)
            return true
        }
        if record(reading, now: now(), askedAt: askedAt, defaults: defaults) {
            DefaultBrowserPrompts.dismissEmptyTabCard(defaults: defaults)
        } else {
            NotificationCenter.default.post(name: DefaultBrowserPrompts.changed, object: nil)
        }
        return true
    }

    private static let inFlight = OSAllocatedUnfairLock(initialState: false)
}
