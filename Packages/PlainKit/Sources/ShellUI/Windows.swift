#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import UIKit

/// Plain's windows. The iPhone Duo's inner screen takes new windows the iPad way; its outer screen and other iPhones do not. Plain offers
/// one only where the window is regular in both size classes and the app may have more than one scene.
public enum Windows {
    public static let activityType = "dev.abrahamgonzalez.plainbrowser.window"
    /// For `SceneState`.
    public static let windowIDKey = "plain.windowID"
    private static let urlKey = "url"
    private static let privateKey = "private"

    public static func canOpenNew(in traits: UITraitCollection) -> Bool {
        UIApplication.shared.supportsMultipleScenes
            && traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular
    }

    /// `url` nil: the start page.
    public static func activity(opening url: URL?, isPrivate: Bool) -> NSUserActivity {
        let activity = NSUserActivity(activityType: activityType)
        var info: [String: Any] = [privateKey: isPrivate]
        if let url { info[urlKey] = url.absoluteString }
        activity.userInfo = info
        return activity
    }

    /// Nil for any other activity.
    public static func request(in activity: NSUserActivity) -> (url: URL?, isPrivate: Bool)? {
        guard activity.activityType == activityType else { return nil }
        let url = (activity.userInfo?[urlKey] as? String).flatMap(URL.init(string:))
        return (url, activity.userInfo?[privateKey] as? Bool ?? false)
    }

    /// Made outside the main actor: UIKit does not say which thread calls it, and a handler written in this main-actor code would trap off the
    /// main thread.
    nonisolated static func refusal(_ failed: @escaping @MainActor () -> Void) -> @Sendable (any Error) -> Void {
        { _ in Task { @MainActor in failed() } }
    }

    /// `failed` runs when the system says no.
    static func openNew(url: URL?, isPrivate: Bool, failed: @escaping @MainActor () -> Void) {
        Signposts.signposter.emitEvent(Signposts.windowOpen)
        var request = UISceneSessionActivationRequest(role: .windowApplication)
        request.userActivity = activity(opening: url, isPrivate: isPrivate)
        UIApplication.shared.activateSceneSession(for: request, errorHandler: refusal(failed))
    }

    /// Connected or in the app switcher, in a stable order.
    static func others(than window: WindowID) -> [(session: UISceneSession, window: WindowID)] {
        SceneState.openSessions.compactMap { session in
            guard let id = SceneState.string(forKey: windowIDKey, in: session).flatMap(UUID.init(uuidString:)),
                  id != window else { return nil }
            return (session, id)
        }
        .sorted { $0.session.persistentIdentifier < $1.session.persistentIdentifier }
    }

    static func activate(_ session: UISceneSession, failed: @escaping @MainActor () -> Void) {
        Signposts.signposter.emitEvent(Signposts.windowSwitch)
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session), errorHandler: refusal(failed))
    }
}
#endif
