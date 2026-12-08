#if os(iOS)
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

    @Test func aColdLaunchTapStartsMessagesAndCompletesOnceOnTheMainThread() async throws {
        var starts = 0
        let delegate = MessagesLaunchReceiver { starts += 1 }
        let response = try Self.response(category: NotificationChoices.category, action: UNNotificationDefaultActionIdentifier, conversation: "c1")
        let calls = await Self.didReceive(delegate, response)
        #expect(calls == [true])
        #expect(starts == 1)
    }

    // MARK: A request's row

    @Test func aRequestRowIsQuietInItsThreadAndKnowsItsRequest() {
        let original = UNMutableNotificationContent()
        original.body = "New friend request"
        original.sound = .default
        original.interruptionLevel = .active
        original.categoryIdentifier = "msg"
        original.userInfo = ["p": ["k": "r"]]
        let asker = ID16.random(), conversation = ID16.random()
        let c = NotificationPresenter.request(RequestRow(body: "Ana wants to add you", requester: asker, conversation: conversation), original: original)
        #expect(c.body == "Ana wants to add you" && c.title.isEmpty && c.sound == nil && c.interruptionLevel == .passive)
        #expect(c.categoryIdentifier == "req" && c.threadIdentifier == "requests")
        #expect(c.userInfo["plain.c"] as? String == conversation.uuidString && c.userInfo["plain.a"] as? String == asker.uuidString)
        #expect(c.userInfo["p"] != nil)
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
    private static func notification(category: String, conversation: String) throws -> UNNotification {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.userInfo = [NotificationChoices.conversationKey: conversation]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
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
}
#endif
