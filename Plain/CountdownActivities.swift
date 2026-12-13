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
    private static var running = false
    private static var dirty = false
    /// The records last written, so an unchanged set is never written again.
    private static var written: [String: CountdownActivityRecord]?
    /// The next moment a card changes by itself (zero, settle): a pass runs then, Plain open.
    private static var boundary: Task<Void, Never>?

    /// Cards this phone started itself; any other live card came by push (tier B). Kept across
    /// launches (code review C1 #5); pruned to the cards that exist.
    private static var localIDs: Set<String> = Set(TestIsolation.defaults.stringArray(forKey: localIDsKey) ?? []) {
        didSet { TestIsolation.defaults.set(Array(localIDs), forKey: localIDsKey) }
    }
    private static let localIDsKey = "messages.countdownLocalActivities"
    /// Pushed cards whose message this phone has not seen: the count of finished queue reads when
    /// each was first seen. One goes only after a later read finished without its message (L9).
    private static var unresolved: [String: Int] = [:]

    /// Live Activities on or off as the system says now, sent with the push token (S2, C13): a
    /// choice made while Plain was not running reaches the server at the next launch.
    private static func sendActivityToken(_ service: MessagesService) {
        if !ActivityAuthorizationInfo().areActivitiesEnabled {
            service.registerActivityToken(nil)
        } else if let token = Activity<CountdownActivityAttributes>.pushToStartToken {
            service.registerActivityToken(token)
        }
    }

    static func install(service: MessagesService) {
        guard !TestIsolation.isActive else { return }
        self.service = service
        // Tier B: the push-to-start token goes to the server with the push token; Live
        // Activities turned off clear it (§14 S2, S16).
        Task { @MainActor in
            for await token in Activity<CountdownActivityAttributes>.pushToStartTokenUpdates { service.registerActivityToken(token) }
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
        Task { @MainActor in
            for await activity in Activity<CountdownActivityAttributes>.activityUpdates {
                watch(activity)
                Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "push")
                schedule()
            }
        }
        sendActivityToken(service)
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                if let service = Self.service { sendActivityToken(service) }
                schedule()
            }
        }
        schedule()
    }

    /// A card's button (`CountdownAnswerIntent`, through `CountdownActivityActions`), even with
    /// Plain not open.
    static func answer(key: String, raw: String) async {
        guard let service = Self.service, let answer = CountdownAnswer(rawValue: raw) else { return }
        let inputs = await service.countdownReminderInputs()
        // Not found: Messages may still be starting, or the message not yet here. The planner
        // decides that card on its next pass, never this tap (code review B2 #6).
        guard let input = inputs.first(where: { $0.key == key }) else {
            schedule()
            return
        }
        guard input.phase == .running else {
            // A button on a card whose countdown ended or stopped: the card goes (§14.8 R14).
            for activity in Activity<CountdownActivityAttributes>.activities where activity.attributes.c == key {
                nonisolated(unsafe) let target = activity
                await target.end(nil, dismissalPolicy: .immediate)
            }
            return
        }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "activity")
        try? await service.answerCountdown(answer, messageID: input.messageID, conversationID: input.conversationID)
        _ = await service.sendDueNow(within: 15)
        await reconcile()
    }

    /// Coalesced, one pass at a time: a request during a pass makes one more after it.
    static func schedule() {
        dirty = true
        guard !running else { return }
        running = true
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            while dirty {
                dirty = false
                await pass()
            }
            running = false
        }
    }

    /// One pass, awaited: a card's button returns only after the card and the reminder follow
    /// the answer (Neon review B #3).
    static func reconcile() async {
        schedule()
        await task?.value
        await MessagesNotifications.current?.reconcileCountdownsAndWait()
    }

    private static func end(_ activity: Activity<CountdownActivityAttributes>, _ why: String) async {
        ending.insert(activity.id)
        Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityEnd, "\(why, privacy: .public)")
        nonisolated(unsafe) let target = activity
        await target.end(nil, dismissalPolicy: .immediate)
    }

    private static func pass() async {
        guard let service, !TestIsolation.isActive else { return }
        let inputs = await service.countdownReminderInputs()
        var activities = Activity<CountdownActivityAttributes>.activities
        for activity in activities { watch(activity) }
        let pruned = localIDs.intersection(activities.map(\.id))
        if pruned != localIDs { localIDs = pruned }
        // Signed out: no card of the account stays (§14 P11).
        switch service.account {
        case .signedOut, .signInAgain, .banned:
            for activity in activities { await end(activity, "signed-out") }
            await write([:])
            return
        default: break
        }
        let catchingUp = await service.countdownCatchingUp()
        let byKey = Dictionary(inputs.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        // One card per countdown: a pushed one wins over a local one (§13.4); the rest end
        // (code review C1 #5).
        for (_, group) in Dictionary(grouping: activities, by: \.attributes.c) where group.count > 1 {
            let keep = group.first(where: { !localIDs.contains($0.id) }) ?? group[0]
            for extra in group where extra.id != keep.id { await end(extra, "duplicate") }
        }
        // A pushed card that disagrees with the encrypted countdown, once this phone has caught
        // up, ends; the bubble is right (R7, G1). A local card may take its place if it may start.
        if !catchingUp {
            for activity in activities where !localIDs.contains(activity.id) {
                guard let input = byKey[activity.attributes.c] else { continue }
                // ContentState.e is server time in Unix seconds for every card (§5.3, §13.4).
                let pushedEnd = activity.content.state.e
                let serverEnd = Double(input.endServerMs) / 1000
                if abs(pushedEnd - serverEnd) > 2 || (activity.content.state.z == 1 && input.phase == .running) {
                    await end(activity, "conflict")
                }
            }
        }
        activities = Activity<CountdownActivityAttributes>.activities.filter { !ending.contains($0.id) }
        let live = Set(activities.filter { $0.activityState == .active || $0.activityState == .stale }.map(\.attributes.c))
        let wall = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let serverNow = ServerTime.shared.now(wallMs: wall)
        let foreground = UIApplication.shared.applicationState == .active
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        let pushed = Set(activities.filter { !localIDs.contains($0.id) }.map(\.attributes.c))
        let plan = CountdownActivityPlanner.plan(inputs, serverNowMs: serverNow, live: live, canStart: foreground && enabled, pushed: pushed)
        // A pushed card whose countdown this phone cannot open yet stays until a queue read that
        // started after it was seen has finished without its message; that read starts now, in
        // the background too (L9, code review C1 #4, Neon review C #1).
        let known = Set(inputs.map(\.key))
        let drains = await service.countdownDrainsCompleted()
        var settledUnknown = Set<String>()
        for key in pushed where !known.contains(key) {
            if let seenAt = unresolved[key] {
                if drains > seenAt { settledUnknown.insert(key) }
            } else {
                unresolved[key] = drains
                Task { @MainActor in
                    let background = UIApplication.shared.beginBackgroundTask(withName: "countdown.catchUp")
                    await service.countdownCatchUp()
                    schedule()
                    if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
                }
            }
        }
        unresolved = unresolved.filter { pushed.contains($0.key) && !known.contains($0.key) }
        // Words only where the Lock Screen may show them (§14.8 R17).
        let previewsAlways = await UNUserNotificationCenter.current().notificationSettings().showPreviewsSetting == .always
        let offsetSeconds = (Double(serverNow) - Double(wall)) / 1000
        var records: [String: CountdownActivityRecord] = [:]
        for card in plan.show {
            let i = card.input
            let words = CountdownActivityPlanner.showsWords(previewsAlways: previewsAlways, isHidden: i.isHidden)
            records[i.key] = CountdownActivityRecord(
                key: i.key, conversationID: i.conversationID, messageID: i.messageID, label: words ? i.label : nil,
                sender: words && !i.isMine ? i.senderName : nil,
                start: Double(ServerTime.shared.wallTime(ofServer: i.startServerMs, wallMs: wall)) / 1000,
                canAnswer: !i.isMine && i.phase == .running, answer: i.myAnswer?.rawValue,
                offset: offsetSeconds
            )
        }
        // The records first (the cards read them when they draw), off the main thread, only when
        // they changed (code review 15).
        await write(records)
        var shown: [String: CountdownActivityRecord] = [:]
        for key in plan.end where known.contains(key) || settledUnknown.contains(key) || !pushed.contains(key) {
            for activity in activities where activity.attributes.c == key { await end(activity, "plan") }
        }
        for card in plan.show {
            let i = card.input
            let serverEnd = Double(i.endServerMs) / 1000
            let wallEnd = Double(ServerTime.shared.wallTime(ofServer: i.endServerMs, wallMs: wall)) / 1000
            let state = CountdownActivityAttributes.ContentState(e: serverEnd, z: card.isNow ? 1 : 0)
            let staleDate = Date(timeIntervalSince1970: wallEnd)
            if let activity = activities.first(where: { $0.attributes.c == i.key }) {
                // Redrawn with the record; pushed cards keep server-owned `e`/`z`/`w` (§13.4).
                let nextState = localIDs.contains(activity.id) ? state : activity.content.state
                nonisolated(unsafe) let target = activity
                await target.update(ActivityContent(state: nextState, staleDate: staleDate))
                shown[i.key] = records[i.key]
            } else {
                do {
                    let activity = try Activity.request(
                        attributes: CountdownActivityAttributes(
                            c: i.key,
                            o: CountdownActivityAttributes.localOrigin(startIntentID: UUID().uuidString)
                        ),
                        content: ActivityContent(state: state, staleDate: staleDate),
                        pushType: nil
                    )
                    localIDs.insert(activity.id)
                    watch(activity)
                    shown[i.key] = records[i.key]
                    await service.noteCountdownActivity(key: i.key, activityID: activity.id, dismissed: false)
                    Signposts.signposter.emitEvent(Signposts.messagesCountdownActivityStart, "local")
                } catch {
                    // Live Activities off or the system's limit: the bubble still counts (§14 S2).
                }
            }
        }
        // Only the cards that exist keep a record (code review 16).
        if shown != records { await write(shown) }
        // The next zero or settle among them: one pass then, while Plain is open (code review 17).
        boundary?.cancel()
        let moments = plan.show.flatMap { [$0.input.endServerMs, $0.input.endServerMs + UInt64(CountdownChoices.settleSeconds) * 1000] }
            .filter { $0 > serverNow }
        if let next = moments.min() {
            let wait = Double(next - serverNow) / 1000 + 0.5
            boundary = Task { @MainActor in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                schedule()
            }
        }
    }

    private static func write(_ records: [String: CountdownActivityRecord]) async {
        guard records != written else { return }
        written = records
        await Task.detached(priority: .utility) { CountdownActivityRecords.write(records) }.value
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
                // Its record goes with it.
                schedule()
                return
            }
        }
    }
}
