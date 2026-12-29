#if os(iOS)
import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing
import UserNotifications

/// The system calls the notification delegate through Objective-C, with a completion handler, and
/// UIKit raises when that handler runs off the main thread: a `nonisolated async` `didReceive`
/// crashed every tap on a notification in TestFlight 2612070100. These tests call the real
/// Objective-C methods by selector, as the system does (for an `async` method that is the thunk
/// the compiler makes), from the main thread, and check where and how often the handler runs.
@MainActor
@Suite struct NotificationDelegateTests {
    // MARK: The response to a tap or an action

    @Test func aTapOnAnotherCategoryCompletesOnceOnTheMainThread() async throws {
        var opened: [String] = []
        let delegate = Self.notifications { opened.append($0) }
        let response = try Self.response(category: "other", action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        let calls = await Self.didReceive(delegate, response)
        #expect(calls == [true])
        #expect(opened.isEmpty)
    }

    @Test func aTapOnAMessageOpensItsChatAndCompletesOnceOnTheMainThread() async throws {
        var opened: [String] = []
        let delegate = Self.notifications { opened.append($0) }
        let response = try Self.response(category: NotificationChoices.category, action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        let calls = await Self.didReceive(delegate, response)
        #expect(calls == [true])
        #expect(opened == ["c1"])
    }

    @Test func aTapOnARequestOpensTheRequestsAndCompletesOnceOnTheMainThread() async throws {
        var opened: [String] = []
        var requests = 0
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { opened.append($0) }, openRequests: { requests += 1 }
        )
        let response = try Self.response(category: NotificationChoices.requestCategory, action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        #expect(await Self.didReceive(delegate, response) == [true])
        #expect(requests == 1 && opened.isEmpty)
        // A dismissal opens nothing.
        let dismissed = try Self.response(category: NotificationChoices.requestCategory, action: UNNotificationDismissActionIdentifier, conversation: "c1")
        #expect(await Self.didReceive(delegate, dismissed) == [true])
        #expect(requests == 1)
    }

    @Test func aTapOnACommentMentionForwardsTapAndSceneID() async {
        var opened: [String] = []
        var mentions: [(tap: CommentMentionTap, sceneID: String?)] = []
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { opened.append($0) }, openCommentMention: { tap, sceneID in mentions.append((tap, sceneID)) }
        )
        let tap = CommentMentionTap(
            accountID: "00000000-0000-7000-8000-000000000001", conversationID: "c1", messageID: "m1",
            host: "nytimes.com", comment: UUID(uuidString: "00000000-0000-7000-8000-0000000000cc")!
        )
        await delegate.respond(to: .init(
            category: NotificationChoices.commentMentionCategory, conversation: "c1", thread: "t1",
            action: UNNotificationDefaultActionIdentifier, text: nil, commentMention: tap, sceneID: "scene-2"
        ))
        await delegate.respond(to: .init(
            category: NotificationChoices.commentMentionCategory, conversation: "c1", thread: "t1",
            action: UNNotificationDefaultActionIdentifier, text: nil, commentMention: tap
        ))
        #expect(opened.isEmpty)
        #expect(mentions.count == 2)
        #expect(mentions.first?.tap.host == "nytimes.com" && mentions.first?.tap.comment == tap.comment)
        #expect(mentions.first?.sceneID == "scene-2")
        #expect(mentions.last?.sceneID == nil)
    }

    @Test func prepareOpenCapturesTicketBeforeAsyncResolutionAndPrepareOpenRequestsRunsForRequests() async throws {
        var gate = IntentGate()
        var capturedTicket: IntentGate.Ticket?
        var events: [String] = []
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { _ in events.append("fallbackOpen") },
            openRequests: { events.append("fallbackRequests") },
            prepareOpen: {
                let ticket = gate.ticket()
                capturedTicket = ticket
                events.append("prepareOpen")
                return { id in events.append("deliver:\(id)") }
            },
            prepareOpenRequests: {
                let ticket = gate.ticket()
                capturedTicket = ticket
                events.append("prepareRequests")
                return { events.append("deliverRequests") }
            }
        )

        // Generic notification without a direct conversation ID awaits `service.conversationID(forPushThread:)`:
        // `prepareOpen` must capture the ticket synchronously before that suspension (F1).
        let generic = try Self.genericResponse(category: NotificationChoices.category, action: UNNotificationDefaultActionIdentifier, thread: "push-ref")
        let task = Task { await delegate.respond(to: MessagesNotifications.ReceivedResponse(generic)) }
        await Task.yield()
        #expect(capturedTicket != nil)
        #expect(events == ["prepareOpen"])
        // A newer user pane change while resolution awaits invalidates the captured ticket.
        gate.request()
        await task.value
        #expect(capturedTicket.map { !gate.isCurrent($0) } == true)

        // Direct message notification: `prepareOpen` runs and hands off to its returned closure.
        events.removeAll()
        let direct = try Self.response(category: NotificationChoices.category, action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        await delegate.respond(to: MessagesNotifications.ReceivedResponse(direct))
        #expect(events == ["prepareOpen", "deliver:c1"])

        // Request notification: `prepareOpenRequests` runs and hands off to its returned closure.
        events.removeAll()
        let req = try Self.response(category: NotificationChoices.requestCategory, action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        await delegate.respond(to: MessagesNotifications.ReceivedResponse(req))
        #expect(events == ["prepareRequests", "deliverRequests"])
    }

    @Test func aColdLaunchTapStartsMessagesAndCompletesOnceOnTheMainThread() async throws {
        var starts = 0
        let delegate = MessagesLaunchReceiver { starts += 1 }
        let response = try Self.response(category: NotificationChoices.category, action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        let calls = await Self.didReceive(delegate, response)
        #expect(calls == [true])
        #expect(starts == 1)
    }

    // MARK: The badge at Sign Out (iPhone 14 Pro, 2026-12-08: badge 1 stayed after Sign Out)

    final class FakeBadgeCenter: BadgeCenter {
        var calls: [String] = []
        func setBadge(_ count: Int) { calls.append("badge \(count)") }
        func removeAllRows() { calls.append("rows") }
    }

    @Test func signingOutClearsTheBadgeAndRowsAndAReturnClearsAgain() async throws {
        let service = MessagesService.preview(signedIn: false)
        let center = FakeBadgeCenter()
        let n = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            badgeCenter: center
        )
        // The preview's account arrives through its event stream.
        for _ in 0..<50 where service.account != .signedOut { try await Task.sleep(for: .milliseconds(10)) }
        #expect(service.account == .signedOut)
        n.apply()
        #expect(center.calls == ["badge 0", "rows"])
        // A push sent before the server heard of the sign-out re-badged the icon while Plain was
        // away: the return to Plain clears it again.
        n.clearIfSignedOut()
        #expect(center.calls == ["badge 0", "rows", "badge 0", "rows"])
    }

    @Test func aSignedInAccountNeverClearsOnReturn() async throws {
        let service = MessagesService.preview()
        let center = FakeBadgeCenter()
        let n = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            badgeCenter: center
        )
        for _ in 0..<50 where !service.account.isReady { try await Task.sleep(for: .milliseconds(10)) }
        #expect(service.account.isReady)
        n.clearIfSignedOut()
        n.applyBadge(.set(4))
        n.applyBadge(.leave)
        #expect(center.calls == ["badge 4"])
    }

    @Test func aPushToASignedOutDeviceShowsNoBadgeAndNothingOfTheAccount() {
        let original = UNMutableNotificationContent()
        original.title = "Ana"
        original.body = "New friend request"
        original.badge = 1
        original.sound = .default
        original.interruptionLevel = .active
        original.categoryIdentifier = "req"
        original.userInfo = ["p": ["k": "r", "r": "x", "s": 0, "rs": 0, "h": "AAAA"]]
        let request = NotificationPresenter.signedOut(original)
        #expect(request.badge == 0 && request.title.isEmpty && request.body == "New friend request")
        #expect(request.sound == nil && request.interruptionLevel == .passive)
        original.categoryIdentifier = "msg"
        original.userInfo = ["p": ["k": "m", "r": "x", "s": 3, "rs": 2, "n": 1, "w": 0, "f": 9]]
        original.body = "hi"
        let message = NotificationPresenter.signedOut(original)
        #expect(message.badge == 0 && message.body == "New message" && message.title.isEmpty)
    }

    // MARK: A request's row

    /// A request alerts as a message does (owner, 2026-12-28): the server's sound and level, never
    /// more, in the requests thread.
    @Test func aRequestRowAlertsAsItsPushAskedInItsThreadAndKnowsItsRequest() {
        let original = UNMutableNotificationContent()
        original.body = "New friend request"
        original.sound = .default
        original.interruptionLevel = .active
        original.categoryIdentifier = "msg"
        original.userInfo = ["p": ["k": "r"]]
        let asker = ID16.random(), conversation = ID16.random()
        let c = NotificationPresenter.request(RequestRow(body: "Ana wants to add you", requester: asker, conversation: conversation), original: original)
        #expect(c.body == "Ana wants to add you" && c.title.isEmpty && c.sound == .default && c.interruptionLevel == .active)
        #expect(c.categoryIdentifier == "req" && c.threadIdentifier == "requests")
        #expect(c.userInfo["plain.c"] as? String == conversation.uuidString && c.userInfo["plain.a"] as? String == asker.uuidString)
        #expect(c.userInfo["p"] != nil)
        // An older server's push, or a retry: quiet stays quiet.
        original.sound = nil
        original.interruptionLevel = .passive
        let row = RequestRow(body: "Ana wants to add you", requester: asker, conversation: conversation)
        let quiet = NotificationPresenter.request(row, original: original)
        #expect(quiet.sound == nil && quiet.interruptionLevel == .passive)
        // Never past a Focus.
        original.interruptionLevel = .timeSensitive
        #expect(NotificationPresenter.request(row, original: original).interruptionLevel == .active)
    }

    /// A request the extension could not open keeps the push's sound: it is a real one, and says
    /// nothing of anyone.
    @Test func anUnopenedRequestAlertsWithTheGenericWords() {
        let original = UNMutableNotificationContent()
        original.body = "New friend request"
        original.sound = .default
        original.interruptionLevel = .active
        original.categoryIdentifier = "req"
        original.userInfo = ["p": ["k": "r", "r": "x", "s": 0, "rs": 0, "h": "AAAA"]]
        let c = NotificationPresenter.unopened(original)
        #expect(c.body == NotificationChoices.requestGenericBody && c.sound == .default && c.interruptionLevel == .active)
    }

    /// Someone blocked here whose block the server has not heard of yet. iOS drops no push without
    /// the filtering entitlement, and may show an emptied one as it was sent, with its sound now:
    /// the row is lowered instead, as a blocked sender's message is.
    @Test func aBlockedAskersPushNeverAlerts() async throws {
        let original = UNMutableNotificationContent()
        original.body = "New friend request"
        original.badge = 3
        original.sound = .default
        original.interruptionLevel = .active
        original.categoryIdentifier = "req"
        original.userInfo = ["p": ["k": "r", "r": "x", "s": 0, "rs": 0, "h": "AAAA"]]
        let c = NotificationPresenter.nothing(original)
        #expect(c.body == NotificationChoices.requestGenericBody && c.sound == nil && c.interruptionLevel == .passive && c.badge == 3)
        // With Plain in front: neither iOS nor the app's card shows it.
        let service = MessagesService.preview()
        try await eventually("the account") { await MainActor.run { service.account.isReady } }
        let delegate = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in }
        )
        let card = Shown()
        delegate.alertSettings = { (false, false) }
        delegate.showInApp = { card.notices.append($0) }
        let blocked = try Self.notification(c)
        #expect(InAppPush(
            identifier: "a", category: c.categoryIdentifier, title: c.title, body: c.body, sounds: false, thread: c.threadIdentifier,
            userInfo: c.userInfo, deliveredAt: Date()
        ).kind == .empty)
        #expect(await Self.willPresent(delegate, blocked).map(\.options) == [0])
        #expect(card.notices.isEmpty)
        original.categoryIdentifier = "msg"
        original.userInfo = ["p": ["k": "c", "r": "x", "s": 3, "rs": 3]]
        #expect(NotificationPresenter.nothing(original).body.isEmpty)
    }

    // MARK: A notification while Plain is active

    @Test func presentingCompletesOnceOnTheMainThreadWithNothingShown() async throws {
        let notification = try Self.notification(category: NotificationChoices.category, conversation: "c1")
        for delegate in [Self.notifications { _ in }, MessagesLaunchReceiver {}] as [NSObject] {
            let calls = await Self.willPresent(delegate, notification)
            #expect(calls.map(\.onMain) == [true])
            #expect(calls.map(\.options) == [0])
        }
    }

    /// A message that comes while Plain is in front: iOS is told to show nothing, and the app's card
    /// gets the row's words. With Plain's notifications off, or no chat unread, nobody hears of it.
    @Test func aPushInFrontGoesToTheAppsCardAndNeverToBoth() async throws {
        let service = MessagesService.preview()
        try await eventually("the list") { await MainActor.run { service.account.isReady && !service.conversations.isEmpty } }
        let chat = try #require(service.conversations.first { ($0.mutedUntil ?? .distantPast) < Date() })
        let delegate = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in }
        )
        var off = false
        let card = Shown()
        delegate.alertSettings = { (off, false) }
        delegate.showInApp = { card.notices.append($0) }
        func push(_ body: String) throws -> UNNotification {
            try Self.notification(category: NotificationChoices.category, conversation: chat.id, title: "Ana", body: body)
        }
        #expect(await Self.willPresent(delegate, try push("See you at 7")).map(\.options) == [0], "iOS shows nothing")
        try await eventually("the card") { await MainActor.run { !card.notices.isEmpty } }
        #expect(card.notices.first?.title == chat.title, "the name the app knows the chat by")
        // Off is off: the next one through is the one after.
        off = true
        #expect(await Self.willPresent(delegate, try push("While off")).map(\.options) == [0])
        off = false
        #expect(await Self.willPresent(delegate, try push("On again")).map(\.options) == [0])
        try await eventually("the card again") { await MainActor.run { card.notices.count > 1 } }
        #expect(card.notices.map(\.body) == ["See you at 7", "On again"])
    }

    /// A friend request while Plain is in front gets the same notice a message does, with its words
    /// and its haptic (felt when the push would have sounded), and never one from iOS too.
    @Test func aRequestInFrontGoesToTheAppsCard() async throws {
        let service = MessagesService.preview()
        try await eventually("the account") { await MainActor.run { service.account.isReady } }
        let delegate = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in }
        )
        let card = Shown()
        delegate.alertSettings = { (false, false) }
        delegate.showInApp = { card.notices.append($0) }
        let original = UNMutableNotificationContent()
        original.body = "New friend request"
        original.sound = .default
        original.interruptionLevel = .active
        original.userInfo = ["p": ["k": "r", "r": "x", "s": 0, "rs": 0, "h": "AAAA"]]
        let row = NotificationPresenter.request(
            RequestRow(body: "Ana wants to add you", requester: ID16.random(), conversation: ID16.random()), original: original
        )
        #expect(await Self.willPresent(delegate, try Self.notification(row)).map(\.options) == [0], "iOS shows nothing")
        try await eventually("the card") { await MainActor.run { !card.notices.isEmpty } }
        let notice = try #require(card.notices.first)
        #expect(notice.push.kind == .request && notice.body == "Ana wants to add you" && notice.title.isEmpty)
        #expect(notice.push.sounds, "felt as a message is")
        #expect(InAppNoticeRules.form(of: notice, on: .init()) == .full)
        #expect(delegate.inAppStanding(notice) == .unread, "it stays its time")
    }

    /// A countdown's reminder is not shown over its own chat, however the push spells the chat's id.
    @Test func aReminderStaysOffItsOwnChat() async throws {
        let service = MessagesService.preview()
        let delegate = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in }
        )
        let id = "0000000A-0000-7000-8000-00000000000B"
        func reminder() async throws -> [UInt] {
            let push = try Self.notification(
                category: CountdownNotifications.reminderCategory, conversation: id.lowercased(), body: "Now",
                identifier: CountdownNotifications.reminderPrefix + "tag.key"
            )
            return await Self.willPresent(delegate, push).map(\.options)
        }
        let shown = (UNNotificationPresentationOptions([.banner, .list, .sound])).rawValue
        #expect(try await reminder() == [shown])
        service.setVisible(true, conversationID: id)
        #expect(try await reminder() == [0], "shown over its own chat")
        service.setVisible(true, conversationID: "another")
        #expect(try await reminder() == [0], "another window's chat brought it back")
        service.setVisible(false, conversationID: id)
        #expect(try await reminder() == [shown])
    }

    /// The extension could not open it and the message is not here either: after the wait, the
    /// chat's name and "New message", then its own words in the same notice. Never another
    /// message's.
    @Test func anUnopenedPushTakesItsWordsWhenTheyCome() async throws {
        let service = MessagesService.preview()
        try await eventually("the list") { await MainActor.run { service.account.isReady && !service.conversations.isEmpty } }
        let chat = try #require(service.conversations.first { $0.unreadCount > 0 && ($0.mutedUntil ?? .distantPast) < Date() })
        let delegate = MessagesNotifications(
            service: service, secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            resolveThread: { $0 == "ref" ? chat.id : nil }
        )
        let card = Shown()
        var store = PushedMessage.missing, asked: Set<String> = []
        delegate.alertSettings = { (false, false) }
        delegate.showInApp = { card.notices.append($0) }
        delegate.pushedMessage = { id, seq in
            asked.insert("\(id == chat.id) \(seq)")
            return store
        }
        let push = try Self.notification(
            category: NotificationChoices.category, conversation: nil, body: NotificationChoices.genericBody, thread: "ref",
            p: ["k": "m", "r": "ref", "s": 41, "rs": 2, "n": 1, "w": 0, "f": 9]
        )
        let start = ContinuousClock.now
        #expect(await Self.willPresent(delegate, push).map(\.options) == [0])
        try await eventually("the name") { await MainActor.run { !card.notices.isEmpty } }
        #expect(ContinuousClock.now - start >= .seconds(FixedChoices.inAppNoticeMessageWait))
        #expect(card.notices.first?.title == chat.title && card.notices.first?.body == NotificationChoices.genericBody)
        store = .message(ID16.random(), line: "Its line", carriesMedia: false)
        try await eventually("its words") { await MainActor.run { card.notices.count == 2 } }
        #expect(card.notices.last?.body == "Its line" && card.notices.last?.isLate == true)
        #expect(asked == ["true 41"], "only the message the push names")
        // There from the start: its words at once, and once.
        let again = try Self.notification(
            category: NotificationChoices.category, conversation: nil, body: NotificationChoices.genericBody, thread: "ref",
            p: ["k": "m", "r": "ref", "s": 42, "rs": 2, "n": 1, "w": 0, "f": 9]
        )
        #expect(await Self.willPresent(delegate, again).map(\.options) == [0])
        try await eventually("the next") { await MainActor.run { card.notices.count == 3 } }
        #expect(card.notices.last?.body == "Its line" && card.notices.last?.isLate == false)
        // Read or unsent meanwhile, with others in the chat still unread: it goes.
        let shown = try #require(card.notices.last)
        #expect(delegate.inAppStanding(shown) == .unread)
        store = .over
        try await eventually("it goes") { await MainActor.run { delegate.inAppStanding(shown) == .over } }
        #expect(card.notices.count == 3)
    }

    // MARK: Calling as the system does

    /// Calls `userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:` and
    /// returns, for each time the handler ran, whether that was on the main thread. Empty: it
    /// never ran within the wait.
    private static func didReceive(_ delegate: NSObject, _ response: UNNotificationResponse) async -> [Bool] {
        let selector = NSSelectorFromString("userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:")
        guard delegate.responds(to: selector) else { return [] }
        typealias Function = @convention(c) (NSObject, Selector, AnyObject?, UNNotificationResponse, @escaping @Sendable @convention(block) () -> Void) -> Void
        let function = unsafeBitCast(delegate.method(for: selector), to: Function.self)
        let calls = Calls<Bool>()
        // The blocks are `@Sendable`, so they belong to no actor: one called off the main thread
        // is recorded, not trapped.
        // No center: neither delegate reads it, and a test process has none of its own.
        function(delegate, selector, nil, response) { calls.add(Thread.isMainThread) }
        return await calls.settled()
    }

    /// The same for `userNotificationCenter:willPresentNotification:withCompletionHandler:`, with
    /// the options the handler got.
    private static func willPresent(_ delegate: NSObject, _ notification: UNNotification) async -> [(onMain: Bool, options: UInt)] {
        let selector = NSSelectorFromString("userNotificationCenter:willPresentNotification:withCompletionHandler:")
        guard delegate.responds(to: selector) else { return [] }
        typealias Function = @convention(c) (NSObject, Selector, AnyObject?, UNNotification, @escaping @Sendable @convention(block) (UInt) -> Void) -> Void
        let function = unsafeBitCast(delegate.method(for: selector), to: Function.self)
        let calls = Calls<(onMain: Bool, options: UInt)>()
        function(delegate, selector, nil, notification) { calls.add((Thread.isMainThread, $0)) }
        return await calls.settled()
    }

    /// What the app's card was given.
    @MainActor private final class Shown { var notices: [InAppNotice] = [] }

    /// What a completion handler was called with, from any thread.
    private final class Calls<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Value] = []

        func add(_ value: Value) {
            lock.withLock { values.append(value) }
        }

        /// Waits up to 10 s for the first call, then a little longer for a second one that must
        /// not come. The main thread stays free meanwhile.
        func settled() async -> [Value] {
            let deadline = ContinuousClock.now + .seconds(10)
            while lock.withLock({ values.isEmpty }), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            try? await Task.sleep(for: .milliseconds(200))
            return lock.withLock { values }
        }
    }

    // MARK: Fixtures

    private static func notifications(open: @escaping @MainActor (String) -> Void) -> MessagesNotifications {
        MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} }, open: open
        )
    }

    /// UserNotifications has no public way to make a notification or a response, so these use its
    /// own class factories by name. Test code only.
    private static func notification(
        category: String, conversation: String?, title: String = "", body: String = "", thread: String = "", p: [String: Any]? = nil,
        identifier: String = UUID().uuidString
    ) throws -> UNNotification {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category
        content.threadIdentifier = thread
        if let conversation { content.userInfo[NotificationChoices.conversationKey] = conversation }
        if let p { content.userInfo["p"] = p }
        return try notification(content, identifier: identifier)
    }

    private static func notification(_ content: UNNotificationContent, identifier: String = UUID().uuidString) throws -> UNNotification {
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        let factory = NSSelectorFromString("notificationWithRequest:date:")
        let made = (UNNotification.self as AnyObject).responds(to: factory)
            ? (UNNotification.self as AnyObject).perform(factory, with: request, with: Date())?.takeUnretainedValue() : nil
        return try #require(made as? UNNotification, "UNNotification has no +notificationWithRequest:date: on this iOS")
    }

    private static func response(category: String, action: String, conversation: String) throws -> UNNotificationResponse {
        let notification = try notification(category: category, conversation: conversation)
        let factory = NSSelectorFromString("responseWithNotification:actionIdentifier:")
        let made = (UNNotificationResponse.self as AnyObject).responds(to: factory)
            ? (UNNotificationResponse.self as AnyObject).perform(factory, with: notification, with: action)?.takeUnretainedValue() : nil
        return try #require(made as? UNNotificationResponse, "UNNotificationResponse has no +responseWithNotification:actionIdentifier: on this iOS")
    }

    private static func genericResponse(category: String, action: String, thread: String) throws -> UNNotificationResponse {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.threadIdentifier = thread
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let noteFactory = NSSelectorFromString("notificationWithRequest:date:")
        let madeNote = (UNNotification.self as AnyObject).responds(to: noteFactory)
            ? (UNNotification.self as AnyObject).perform(noteFactory, with: request, with: Date())?.takeUnretainedValue() : nil
        let notification = try #require(madeNote as? UNNotification, "UNNotification has no +notificationWithRequest:date: on this iOS")
        let factory = NSSelectorFromString("responseWithNotification:actionIdentifier:")
        let made = (UNNotificationResponse.self as AnyObject).responds(to: factory)
            ? (UNNotificationResponse.self as AnyObject).perform(factory, with: notification, with: action)?.takeUnretainedValue() : nil
        return try #require(made as? UNNotificationResponse, "UNNotificationResponse has no +responseWithNotification:actionIdentifier: on this iOS")
    }
}
#endif
