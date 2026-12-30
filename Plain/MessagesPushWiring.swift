import Messages
import MessagesCore
import UIKit

/// Connects Messages' notifications to the app: the device token, the inline reply, a tap on a
/// notification, the rows and badge, and the Share extension's records. Call `install` once, where the
/// app makes its `MessagesService`.
@MainActor
enum MessagesPushWiring {
    /// - Parameters:
    ///   - open: shows a conversation.
    ///   - openRequests: shows the friend requests.
    ///   - openCommentMention: a mention row's tap: the pending route.
    ///   - openNotices: shows Notices (a tap on the account update).
    ///   - accountUpdated: the account update arrived while Plain is in front.
    ///   - openSite: shows a site's comments (a tap on a site claim's push).
    ///   - siteUpdated: a site claim's push arrived while Plain is in front.
    static func install(
        service: MessagesService, open: @escaping @MainActor (_ conversationID: String) -> Void,
        openRequests: @escaping @MainActor () -> Void,
        openCommentMention: @escaping @MainActor (CommentMentionTap, String?) -> Void,
        openNotices: @escaping @MainActor () -> Void,
        accountUpdated: @escaping @MainActor () -> Void,
        openSite: @escaping @MainActor (_ host: String) -> Void,
        siteUpdated: @escaping @MainActor () -> Void,
        prepareOpen: (@MainActor () -> (@MainActor (_ conversationID: String) -> Void))? = nil,
        prepareOpenRequests: (@MainActor () -> (@MainActor () -> Void))? = nil,
        effectsRunner: CountdownEffectsRunner? = nil,
        activityKit: SystemActivityKit? = nil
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
            openSite: openSite,
            siteUpdated: siteUpdated,
            prepareOpen: prepareOpen,
            prepareOpenRequests: prepareOpenRequests,
            effectsRunner: effectsRunner
        )
        // Countdowns' Live Activities run through the one `CountdownEffectsRunner`.
        if let activityKit, let effectsRunner {
            CountdownActivities.install(service: service, activityKit: activityKit, runner: effectsRunner)
        }
        // The card wears the chosen app icon's colors, and a change redraws the cards that are up.
        CountdownCardIconSync.start(runner: effectsRunner)
    }
}

/// One background task for an inline reply's send: begun when made, ended once, by the send or by
/// iOS's expiry.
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
