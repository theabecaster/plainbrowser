import BackgroundTasks
import BrowserCore
import UIKit

// A test build opened any other way than for its probe (`TestBuildGuard`,
// docs/research/passwords-probe.md): one screen, and nothing of the app. No store is opened, no
// sync or Messages started, nothing registered, nothing written. `main.swift` picks this app
// delegate before any of the app's own code runs; the scene delegate shows `StoppedScreen` and
// returns before it reaches the app's services.

/// The app delegate of a stopped launch.
final class StoppedAppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // iOS may launch the app for a background task the real app asked for earlier, and it
        // insists on a handler for every task the Info.plist names: each ends at once, undone.
        let tasks = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        for identifier in tasks {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { $0.setTaskCompleted(success: false) }
        }
        return true
    }

    /// A silent push (iCloud sync's) wakes the app: nothing is fetched.
    func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        completionHandler(.noData)
    }
}

/// What a stopped launch shows.
enum StoppedScreen {
    static func show(in windowScene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: windowScene)
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        let title = UILabel()
        title.text = TestBuildGuard.stoppedTitle
        title.font = .preferredFont(forTextStyle: .title2)
        let text = UILabel()
        text.text = TestBuildGuard.stoppedText
        text.font = .preferredFont(forTextStyle: .body)
        text.textColor = .secondaryLabel
        text.accessibilityIdentifier = TestBuildGuard.stoppedIdentifier
        let stack = UIStackView(arrangedSubviews: [title, text])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for label in [title, text] {
            label.numberOfLines = 0
            label.textAlignment = .center
            label.adjustsFontForContentSizeCategory = true
        }
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: controller.view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: controller.view.layoutMarginsGuide.trailingAnchor),
        ])
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return window
    }
}
