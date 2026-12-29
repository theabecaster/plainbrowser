import ActivityKit
import BrowserCore
import Messages
import MessagesCore
import PerfSignposts
import PlainShared
import UIKit
import os

/// Thin app bootstrap for countdown Live Activities (build/l2-design-plan.md §5.1, §5.2):
/// forwards push-to-start tokens to `MessagesService`, bridges `SystemActivityKit.events()` to
/// `CountdownEffectsRunner` under a `"countdown.effects"` background task assertion, triggers
/// launch reconciliation, and delegates Live Activity intent answers to the runner.
@MainActor
enum CountdownActivities {
    private static var service: MessagesService?
    private static var runner: CountdownEffectsRunner?
    private static var eventsTask: Task<Void, Never>?
    private static var activeObserver: (any NSObjectProtocol)?
    /// The runner's own ActivityKit wrapper: a card answer's marks go through it, ordered with the
    /// runner's updates. Before Messages started (a probe card), one of the answer flow's own.
    fileprivate static var activityKit: SystemActivityKit?

    /// Live Activities on or off as the system says now, sent with the push token (§14 S2, C13):
    /// a choice made while Plain was not running reaches the server at the next launch.
    private static func sendActivityToken(_ service: MessagesService) {
        if !ActivityAuthorizationInfo().areActivitiesEnabled {
            service.registerActivityToken(nil)
        } else if let token = Activity<CountdownActivityAttributes>.pushToStartToken {
            service.registerActivityToken(token)
        }
    }

    static func install(service: MessagesService, activityKit: SystemActivityKit, runner: CountdownEffectsRunner) {
        guard !TestIsolation.isActive else { return }
        self.service = service
        self.runner = runner
        self.activityKit = activityKit

        // Tier B: push-to-start token follows Live Activities enablement (§14 S2, S16).
        Task { @MainActor in
            for await token in Activity<CountdownActivityAttributes>.pushToStartTokenUpdates {
                service.registerActivityToken(token)
            }
        }
        Task { @MainActor in
            for await enabled in ActivityAuthorizationInfo().activityEnablementUpdates {
                if !enabled {
                    service.registerActivityToken(nil)
                } else if let token = Activity<CountdownActivityAttributes>.pushToStartToken {
                    service.registerActivityToken(token)
                }
            }
        }
        sendActivityToken(service)
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                if let service = Self.service { sendActivityToken(service) }
            }
        }

        // Trigger 13 (l2-design-plan §5.2): ActivityKit events run the pass to completion under a
        // `"countdown.effects"` background task assertion so pushed cards end on the first pass
        // (R5) even when Plain wakes in the background.
        eventsTask?.cancel()
        nonisolated(unsafe) let stream = activityKit.events()
        eventsTask = Task.detached(priority: .utility) {
            for await event in stream {
                if Task.isCancelled { break }
                let bg = await MainActor.run { EffectsBackgroundTask(name: "countdown.effects") }
                await runner.handleActivityEvent(event)
                await runner.waitUntilIdle()
                await MainActor.run { bg.end() }
            }
        }

        // The notification extension wrote or redacted a card's record while Plain runs (often
        // woken in the background by the card's push-to-start): one bounded pass redraws the card
        // from it (the extension sees no Live Activities and cannot; countdown-card-closed).
        if let prefix = Bundle.main.bundleIdentifier {
            let name = MessagesSharedEnvironment.countdownRecordNotification(bundlePrefix: prefix)
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil,
                { _, _, _, _, _ in Task { @MainActor in CountdownActivities.boundedPass(launch: false) } },
                name as CFString, nil, .deliverImmediately
            )
        }

        // Trigger 1 (l2-design-plan §5.2): launch seeds redrawPendingCardIDs for all live cards
        // and runs the recovery pass (open intents, signOutOpen, legacy 2-part notification IDs).
        boundedPass(launch: true)
    }

    /// One pass (the launch's, or a redraw after the extension's record), under a background task
    /// that always ends: when the pass settles, or after `CountdownChoices.backgroundPassSeconds`.
    static func boundedPass(launch: Bool) {
        guard let runner else { return }
        let bg = EffectsBackgroundTask(name: "countdown.effects")
        // The limit counts from here, the whole of the work included: at it the background task
        // ends whatever is left (the pass itself stops when iOS suspends Plain).
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(CountdownChoices.backgroundPassSeconds))
            bg.end()
        }
        Task {
            if launch {
                await runner.handleLaunch()
            } else {
                await runner.schedulePass()
            }
            _ = await runner.waitUntilSettled(within: CountdownChoices.backgroundPassSeconds)
            // iOS is asked to wake Plain when a record left is over (deleted at that pass).
            MessagesBackgroundRefresh.schedule(forCards: true)
            // A card file's temp copy left by a write cut short goes after 2 minutes (a write takes milliseconds).
            await Task.detached(priority: .utility) { CountdownCardLeftovers.remove() }.value
            await MainActor.run { bg.end() }
        }
    }

    /// A launch in the background while a countdown card is up (the card's push-to-start wakes
    /// Plain, Apple: "wakes up your app, and grants it background runtime"): Messages starts, so
    /// the launch pass writes the card's record and redraws it. Measured: docs/research/notes.md,
    /// "A countdown card while Plain is closed".
    ///
    /// The launch can also come before its card is listed (measured: the launch saw no card, the
    /// card came a moment later): Messages starts when a countdown card appears within
    /// `CountdownChoices.backgroundCardWaitSeconds`, then the wait ends.
    ///
    /// Asked at once, off the main thread: every start looks like a background one at this point,
    /// and the first question to ActivityKit held each start's window back (docs/perf-log.md,
    /// 2026-12-28).
    static func startMessagesForACard(
        isUp: @escaping @Sendable () -> Bool = { !Activity<CountdownActivityAttributes>.activities.isEmpty },
        appears: @escaping @Sendable () async -> Bool = {
            var cards = Activity<CountdownActivityAttributes>.activityUpdates.makeAsyncIterator()
            return await cards.next() != nil
        },
        _ start: @escaping @MainActor @Sendable () -> Void
    ) {
        let watch = Task.detached(priority: .userInitiated) {
            if !isUp() {
                guard await appears() else { return }
            }
            await start()
        }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(CountdownChoices.backgroundCardWaitSeconds))
            watch.cancel()
        }
    }

    /// Triggers 5–6 (l2-design-plan §5.2): a Live Activity card button (`CountdownAnswerIntent`
    /// through `CountdownActivityActions`) revalidates the signed-in account tag against the card's
    /// `attributes.a` (§13.4) before routing through `CountdownEffectsRunner`.
    /// Why a card's answer stopped before it was taken (owner, 2026-12-18: "the In and options
    /// buttons on the Live Activity don't work at all"): every early return emits
    /// `messages.countdown.answerDropped` with a fixed reason and the app state, so a tap that does
    /// nothing shows why in Instruments. A signpost, not a log line: V5 (chat-timer-plan §14.6)
    /// keeps countdown sources free of logging, and no key, tag or words are in the event.
    private static func dropped(_ reason: StaticString, _ state: String) {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswerDropped, "\(String(describing: reason), privacy: .public) (\(state, privacy: .public))")
    }

    /// A card's answer through to the card (countdown-answer-pending): waiting on the card at
    /// once, taken by `take`, sent by `finish` after the card has settled.
    static let cardAnswers = CountdownCardAnswerFlow(surface: ActivityKitAnswerSurface())

    static func answer(key: String, raw: String, accountTag: String?) async {
        #if DEBUG
        let probe = CountdownActivityProbe.isProbeCard(key: key, accountTag: accountTag)
        #else
        let probe = false
        #endif
        // Messages first, so the card's marks go through the runner's own ActivityKit wrapper.
        if !probe { _ = AppServices.shared.startMessages() }
        var taken: Taken?
        var finished = false
        let outcome = await cardAnswers.answer(key: key, answer: raw, accountTag: accountTag) {
            #if DEBUG
            // A probe card's button (CountdownCardButtonsTests): written down, nothing sent.
            if probe, let outcome = await CountdownActivityProbe.takeAnswer(key: key, answer: raw, accountTag: accountTag) { return outcome }
            #endif
            taken = await take(key: key, raw: raw, accountTag: accountTag)
            guard let taken else { return .refused }
            // The pass did not settle in time, so the card may not show the answer yet: it keeps
            // waiting through the send and the last pass.
            if !taken.settled {
                await finish(taken)
                finished = true
            }
            return .taken
        }
        if outcome == nil { dropped("an answer on this card was still waiting", "-") }
        if let taken, !finished { await finish(taken) }
    }

    /// A tap on a card drawn while an answer waited: nothing is answered.
    static func tappedDuringWait(key: String, accountTag: String?) async {
        await cardAnswers.ignore(key: key, accountTag: accountTag)
        dropped("an answer on this card was still waiting", "-")
    }

    /// An answer the runner took: what `finish` needs to send it.
    struct Taken {
        let service: MessagesService
        let runner: CountdownEffectsRunner
        let accountTag: String
        let state: String
        let deadline: ContinuousClock.Instant
        let background: EffectsBackgroundTask
        /// The runner's pass settled within the budget: the card shows the answer.
        var settled = false

        var remainingSeconds: TimeInterval {
            let (seconds, attoseconds) = ContinuousClock.now.duration(to: deadline).components
            return max(0, Double(seconds) + Double(attoseconds) / 1e18)
        }
    }

    /// Up to the card's own redraw: the runner takes the answer and its pass draws the record.
    private static func take(key: String, raw: String, accountTag: String?) async -> Taken? {
        // Read once, before any await: what the app was when the tap arrived.
        let state = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        guard let service, let runner else {
            dropped(service == nil ? "Messages not started" : "no countdown runner", state)
            return nil
        }
        guard let answer = CountdownAnswer(rawValue: raw) else {
            dropped("unknown answer", state)
            return nil
        }
        guard let accountTag, !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else {
            dropped("the card has no account tag", state)
            return nil
        }
        let bg = EffectsBackgroundTask(name: "countdown.effects")
        let deadline = ContinuousClock.now + .seconds(CountdownChoices.notificationAnswerBudgetSeconds)
        let signedInTag = await service.countdownAccountTag()
        guard CountdownActivityRecord.matchesAccountTag(signedInTag, cardAccountTag: accountTag) else {
            dropped(signedInTag == nil ? "no signed-in account tag" : "the card is another account's", state)
            bg.end()
            return nil
        }
        let accepted = await runner.handleCardAnswer(answer, for: key, cardAccountTag: accountTag)
        guard accepted else {
            dropped("the countdown runner did not take it", state)
            bg.end()
            return nil
        }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "activity")
        var taken = Taken(service: service, runner: runner, accountTag: accountTag, state: state, deadline: deadline, background: bg)
        let drainBudget = taken.remainingSeconds
        if drainBudget > 0 {
            taken.settled = await runner.waitUntilSettled(within: drainBudget)
        }
        return taken
    }

    /// After the card settled: the answer goes to the server and a last pass runs, within the
    /// answer's budget.
    private static func finish(_ taken: Taken) async {
        defer { taken.background.end() }
        let stillSignedInTag = await taken.service.countdownAccountTag()
        guard CountdownActivityRecord.matchesAccountTag(stillSignedInTag, cardAccountTag: taken.accountTag) else {
            dropped("the signed-in account changed after it was taken", taken.state)
            return
        }
        let sendBudget = taken.remainingSeconds
        if sendBudget > 0 {
            _ = await taken.service.sendDueNow(within: sendBudget)
        }
        let finishBudget = taken.remainingSeconds
        if finishBudget > 0 {
            await taken.runner.schedulePass()
            _ = await taken.runner.waitUntilSettled(within: finishBudget)
        }
    }
}

/// The live countdown cards, for `CountdownCardAnswerFlow`: marks go through the runner's
/// `SystemActivityKit` (its core orders them with the runner's updates and keeps the card's own
/// stamp), or, before Messages started, through one of the flow's own.
@MainActor
final class ActivityKitAnswerSurface: CountdownCardAnswerSurface {
    private lazy var ownKit = SystemActivityKit(clock: nil, recordStore: nil)

    @discardableResult
    func mark(
        key: String, accountTag: String?,
        _ change: @escaping @Sendable (CountdownActivityAttributes.ContentState) -> CountdownActivityAttributes.ContentState?
    ) async -> CountdownActivityAttributes.ContentState? {
        let kit = CountdownActivities.activityKit ?? ownKit
        return await kit.mark(key: key, accountTag: accountTag, change)
    }
}

@MainActor
final class EffectsBackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
