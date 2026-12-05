import Messages
import MessagesCore
import UIKit

/// Connects Messages' notifications to the app (PlainKit's `MessagesNotifications`): the device
/// token, the inline reply, a tap on a notification, the rows and badge, and the Share
/// extension's records. Call `install` once, where the app makes its `MessagesService`.
@MainActor
enum MessagesPushWiring {
    /// - Parameter open: shows a conversation (a tap on its notification).
    static func install(service: MessagesService, open: @escaping @MainActor (_ conversationID: String) -> Void) {
        // The fixtures service has no account on a server: nothing shared, nothing registered.
        let environment = MessagesService.wantsFixtures ? nil : MessagesSharedEnvironment.current(
            api: service.apiBaseURL, bundlePrefix: Bundle.main.bundleIdentifier
        )
        MessagesNotifications.install(
            service: service,
            secrets: environment.map { KeychainSecretStore.make(configuration: $0.keychain, process: .app) },
            environment: environment,
            registerForRemote: { UIApplication.shared.registerForRemoteNotifications() },
            open: open
        )
    }
}
