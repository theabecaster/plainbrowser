import BrowserCore
import Messages
import PlainShared
import ShellUI
import UIKit

final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Windows a test run opened never come back in the user's app (`SceneState`).
        SceneState.destroyTestSessions()
        // A notification can launch Plain; Messages is made after the first frame.
        MessagesLaunchReceiver.install { AppServices.shared.startMessages() }
        // Messages' entry points show from the first frame; the service is made after it
        // (`startMessages`).
        MessagesEntry.isOffered = true
        MessagesEntry.makeService = { _ = AppServices.shared.startMessages() }
        MessagesBackgroundRefresh.register()
        // A countdown card's button can launch Plain in the background: its intent starts Messages if
        // nothing has, after the card shows the answer waiting.
        CountdownActivityActions.answer = { key, answer, accountTag in
            await CountdownActivities.answer(key: key, raw: answer, accountTag: accountTag)
        }
        CountdownActivityActions.tappedDuringWait = { key, accountTag in
            await CountdownActivities.tappedDuringWait(key: key, accountTag: accountTag)
        }
        // Woken in the background with a countdown card up (its push-to-start): Messages starts now,
        // so the card gets its words and photo while Plain stays closed.
        if application.applicationState == .background, !TestIsolation.isActive {
            CountdownActivities.startMessagesForACard { _ = AppServices.shared.startMessages() }
        }
        #if DEBUG
        AppServices.shared.startTestCommentMentionTapIfRequested()
        // Fallback if the install in `main.swift` missed (idempotent); a late install suppresses
        // synthetic stops for the whole run.
        TestAnimationIdle.balanceFreedStatesIfTesting()
        IdleProbe.startIfRequested()
        TestKeyboard.keepSoftwareKeyboardIfTesting()
        #endif
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
    }

    /// The APNs device token, for Messages' pushes. `MessagesNotifications` asks for it once Messages is
    /// in use. A failure needs nothing: messages still arrive over the event stream while Plain is open,
    /// and the next launch asks again.
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MessagesNotifications.didRegister(token: deviceToken)
    }

    /// The menu bar (iPadOS) and the Command-key overlay (ShellUI's `BrowserCommands`).
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        BrowserCommands.build(builder)
    }

    /// Windows the user closed for good (swiped away in the app switcher): their tabs become a recently
    /// closed batch each.
    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        let windows = sceneSessions.compactMap {
            SceneState.string(forKey: Windows.windowIDKey, in: $0).flatMap(UUID.init(uuidString:))
        }
        guard !windows.isEmpty else { return }
        AppServices.shared.stores.tabs.discard(windows)
    }
}
