import ActivityKit
import BrowserCore
import Messages
import MessagesCore
import PerfSignposts
import PlainShared
import UIKit
import UserNotifications

/// Countdowns' Live Activities on this phone (docs/research/chat-timer-plan.md §13.4): the planner
/// decides which (`CountdownActivityPlanner`), this starts them in the foreground, updates and ends
/// them, writes the App Group records the cards read, and answers from a card's buttons. Runs at
/// launch, at foreground and whenever Messages changes.
@MainActor
enum CountdownActivities {
    private static var service: MessagesService?
    private static var task: Task<Void, Never>?
    private static var watched: Set<String> = []
    private static var ending: Set<String> = []

    static func install(service: MessagesService) {
        self.service = service
        // A card's button runs here (`CountdownAnswerIntent`), even with Plain not open.
        CountdownActivityActions.answer = { key, raw in
            guard let service = Self.service, let answer = CountdownAnswer(rawValue: raw) else { return }
            let inputs = await service.countdownReminderInputs()
            guard let input = inputs.first(where: { $0.key == key }) else { return }
            Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "activity")
            try? await service.answerCountdown(answer, messageID: input.messageID, conversationID: input.conversationID)
            _ = await service.sendDueNow(within: 15)
            await reconcile()
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in schedule() }
        }
        schedule()
    }

    /// Coalesced: a burst of changes makes one pass.
    static func schedule() {
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await reconcile()
        }
    }

    static func reconcile() async {
        guard let service, !TestIsolation.isActive else { return }
        let inputs = await service.countdownReminderInputs()
        let activities = Activity<CountdownActivityAttributes>.activities
        for activity in activities { watch(activity) }
        let live = Set(activities.filter { $0.activityState == .active || $0.activityState == .stale }.map(\.attributes.c))
        let wall = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let serverNow = ServerTime.shared.now(wallMs: wall)
        let foreground = UIApplication.shared.applicationState == .active
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        let plan = CountdownActivityPlanner.plan(inputs, serverNowMs: serverNow, live: live, canStart: foreground && enabled)
        // Words only where the Lock Screen may show them (§14.8 R17).
        let previewsAlways = await UNUserNotificationCenter.current().notificationSettings().showPreviewsSetting == .always
        var records: [String: CountdownActivityRecord] = [:]
        for card in plan.show {
            let i = card.input
            let words = previewsAlways && !i.isHidden
            records[i.key] = CountdownActivityRecord(
                key: i.key, conversationID: i.conversationID, messageID: i.messageID, label: words ? i.label : nil,
                sender: words && !i.isMine ? i.senderName : nil,
                start: Double(ServerTime.shared.wallTime(ofServer: i.startServerMs, wallMs: wall)) / 1000,
                canAnswer: !i.isMine && i.phase == .running, answer: i.myAnswer?.rawValue
            )
        }
        CountdownActivityRecords.write(records)
        for key in plan.end {
            for activity in activities where activity.attributes.c == key {
                ending.insert(activity.id)
                Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityEnd, "plan")
                nonisolated(unsafe) let target = activity
                await target.end(nil, dismissalPolicy: .immediate)
            }
        }
        for card in plan.show {
            let i = card.input
            let end = Double(ServerTime.shared.wallTime(ofServer: i.endServerMs, wallMs: wall)) / 1000
            let state = CountdownActivityAttributes.ContentState(e: end, z: card.isNow ? 1 : nil)
            let staleDate = Date(timeIntervalSince1970: end)
            if let activity = activities.first(where: { $0.attributes.c == i.key }) {
                // Redrawn with the record and the end as the bubble has them (G1: the bubble wins).
                nonisolated(unsafe) let target = activity
                await target.update(ActivityContent(state: state, staleDate: staleDate))
            } else {
                do {
                    let activity = try Activity.request(
                        attributes: CountdownActivityAttributes(c: i.key), content: ActivityContent(state: state, staleDate: staleDate), pushType: nil
                    )
                    watch(activity)
                    await service.noteCountdownActivity(key: i.key, activityID: activity.id, dismissed: false)
                    Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "local")
                } catch {
                    // Live Activities off or the system's limit: the bubble still counts (§14 S2).
                }
            }
        }
    }

    /// A card the person swiped away is never started again for that countdown (§14.8 R8): only
    /// a dismissal ActivityKit reports, never one Plain asked for.
    private static func watch(_ activity: Activity<CountdownActivityAttributes>) {
        guard watched.insert(activity.id).inserted else { return }
        let key = activity.attributes.c
        let id = activity.id
        Task { @MainActor in
            for await state in activity.activityStateUpdates {
                guard state == .dismissed || state == .ended else { continue }
                let byUs = ending.remove(id) != nil
                if state == .dismissed, !byUs { await service?.noteCountdownActivity(key: key, activityID: nil, dismissed: true) }
                watched.remove(id)
                return
            }
        }
    }
}
