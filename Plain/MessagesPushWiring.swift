import Messages
import MessagesCore
import UIKit

/// Connects Messages' notifications to the app (PlainKit's `MessagesNotifications`): the device
/// token, the inline reply, a tap on a notification, the rows and badge, and the Share
/// extension's records. Call `install` once, where the app makes its `MessagesService`.
@MainActor
enum MessagesPushWiring {
    /// - Parameters:
    ///   - open: shows a conversation (a tap on its notification).
    ///   - openRequests: shows the friend requests (a tap on a request's notification).
    ///   - openCommentMention: a mention row's tap (comment mentions): the pending route.
    ///   - openNotices: shows Notices (a tap on the account update).
    ///   - accountUpdated: the account update arrived while Plain is in front.
    static func install(
        service: MessagesService, open: @escaping @MainActor (_ conversationID: String) -> Void,
        openRequests: @escaping @MainActor () -> Void,
        openCommentMention: @escaping @MainActor (CommentMentionTap, String?) -> Void,
        openNotices: @escaping @MainActor () -> Void,
        accountUpdated: @escaping @MainActor () -> Void,
        prepareOpen: (@MainActor () -> (@MainActor (_ conversationID: String) -> Void))? = nil,
        prepareOpenRequests: (@MainActor () -> (@MainActor () -> Void))? = nil
    ) {
        // The fixtures service has no account on a server: nothing shared, nothing registered.
        let environment = MessagesService.wantsFixtures ? nil : MessagesSharedEnvironment.current(
            api: service.apiBaseURL, bundlePrefix: Bundle.main.bundleIdentifier
        )
        MessagesNotifications.install(
            service: service,
            secrets: environment.map { KeychainSecretStore.make(configuration: $0.keychain, process: .app) },
            environment: environment,
            registerForRemote: { UIApplication.shared.registerForRemoteNotifications() },
            keepAlive: {
                // An inline reply's send runs to its end even when iOS would suspend Plain.
                let task = ReplyBackgroundTask()
                return { task.end() }
            },
            open: open,
            openRequests: openRequests,
            openCommentMention: openCommentMention,
            openNotices: openNotices,
            accountUpdated: accountUpdated,
            prepareOpen: prepareOpen,
            prepareOpenRequests: prepareOpenRequests
        )
        // Countdowns' Live Activities follow every reminder pass (docs/research/chat-timer-plan.md §13.4).
        CountdownActivities.install(service: service)
        CountdownReminders.passed = { CountdownActivities.schedule() }
    }
}

/// One background task for an inline reply's send: begun when made, ended once (by the send or
/// by iOS's expiry, whichever comes first).
@MainActor
private final class ReplyBackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Messages reply") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
