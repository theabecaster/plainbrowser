import ActivityKit
import BrowserCore
import Messages
import MessagesCore
import PerfSignposts
import PlainShared
import UIKit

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

        // Trigger 1 (l2-design-plan §5.2): launch seeds redrawPendingCardIDs for all live cards
        // and runs the recovery pass (open intents, signOutOpen, legacy 2-part notification IDs).
        Task {
            let bg = EffectsBackgroundTask(name: "countdown.effects")
            await runner.handleLaunch()
            await runner.waitUntilIdle()
            bg.end()
        }
    }

    /// Triggers 5–6 (l2-design-plan §5.2): a Live Activity card button (`CountdownAnswerIntent`
    /// through `CountdownActivityActions`) revalidates the signed-in account tag against the card's
    /// `attributes.a` (§13.4) before routing through `CountdownEffectsRunner`.
    static func answer(key: String, raw: String, accountTag: String?) async {
        guard let service, let runner, let answer = CountdownAnswer(rawValue: raw),
              let accountTag, !accountTag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
        else { return }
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
        guard CountdownActivityRecord.matchesAccountTag(signedInTag, cardAccountTag: accountTag) else { return }
        let accepted = await runner.handleCardAnswer(answer, for: key, cardAccountTag: accountTag)
        guard accepted else { return }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "activity")
        let drainBudget = remainingBudgetSeconds()
        if drainBudget > 0 {
            _ = await runner.waitUntilSettled(within: drainBudget)
        }
        let stillSignedInTag = await service.countdownAccountTag()
        guard CountdownActivityRecord.matchesAccountTag(stillSignedInTag, cardAccountTag: accountTag) else { return }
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
