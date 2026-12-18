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
    static var cardsAreLive: Bool {
        !Activity<CountdownActivityAttributes>.activities.isEmpty
    }

    /// A background launch can come before its card is listed (measured: the launch saw no card,
    /// the card came a moment later): Messages starts when a countdown card appears within
    /// `CountdownChoices.backgroundCardWaitSeconds`, then the wait ends.
    static func startMessagesWhenACardAppears(_ start: @escaping @MainActor () -> Void) {
        let watch = Task { @MainActor in
            for await _ in Activity<CountdownActivityAttributes>.activityUpdates {
                start()
                return
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(CountdownChoices.backgroundCardWaitSeconds))
            watch.cancel()
        }
    }

    /// Triggers 5–6 (l2-design-plan §5.2): a Live Activity card button (`CountdownAnswerIntent`
    /// through `CountdownActivityActions`) revalidates the signed-in account tag against the card's
    /// `attributes.a` (§13.4) before routing through `CountdownEffectsRunner`.
    /// Why a card's answer stopped before it was taken (owner, 2026-12-18: "the In and options
    /// buttons on the Live Activity don't work at all"): every early return says so, so a tap that
    /// does nothing leaves its reason in the system log. No key, tag or words are logged.
    static let cardLog = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "countdown-card")

    static func answer(key: String, raw: String, accountTag: String?) async {
        // Read once, before any await: what the app was when the tap arrived.
        let state = switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        guard let service, let runner else {
            cardLog.error("card answer dropped: Messages not started (service \(service != nil, privacy: .public), runner \(runner != nil, privacy: .public), \(state, privacy: .public))")
            return
        }
        guard let answer = CountdownAnswer(rawValue: raw) else {
            cardLog.error("card answer dropped: unknown answer")
            return
        }
        guard let accountTag, !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else {
            cardLog.error("card answer dropped: the card has no account tag")
            return
        }
        let bg = EffectsBackgroundTask(name: "countdown.effects")
        defer { bg.end() }
        let deadline = ContinuousClock.now + .seconds(CountdownChoices.notificationAnswerBudgetSeconds)
        let remainingBudgetSeconds: () -> TimeInterval = {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let (seconds, attoseconds) = remaining.components
            let total = Double(seconds) + Double(attoseconds) / 1e18
            return max(0, total)
        }
        let signedInTag = await service.countdownAccountTag()
        guard CountdownActivityRecord.matchesAccountTag(signedInTag, cardAccountTag: accountTag) else {
            cardLog.error("card answer dropped: \(signedInTag == nil ? "no signed-in account tag" : "the card is another account's", privacy: .public) (\(state, privacy: .public))")
            return
        }
        let accepted = await runner.handleCardAnswer(answer, for: key, cardAccountTag: accountTag)
        guard accepted else {
            cardLog.error("card answer dropped: the countdown runner did not take it (\(state, privacy: .public))")
            return
        }
        cardLog.notice("card answer taken (\(state, privacy: .public))")
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "activity")
        let drainBudget = remainingBudgetSeconds()
        if drainBudget > 0 {
            _ = await runner.waitUntilSettled(within: drainBudget)
        }
        let stillSignedInTag = await service.countdownAccountTag()
        guard CountdownActivityRecord.matchesAccountTag(stillSignedInTag, cardAccountTag: accountTag) else {
            cardLog.error("card answer not sent now: the signed-in account changed after it was taken")
            return
        }
        let sendBudget = remainingBudgetSeconds()
        if sendBudget > 0 {
            _ = await service.sendDueNow(within: sendBudget)
        }
        let finishBudget = remainingBudgetSeconds()
        if finishBudget > 0 {
            await runner.schedulePass()
            _ = await runner.waitUntilSettled(within: finishBudget)
        }
    }
}

@MainActor
private final class EffectsBackgroundTask {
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
