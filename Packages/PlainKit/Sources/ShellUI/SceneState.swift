#if canImport(UIKit)
import BrowserCore
import UIKit

/// Per-window state that comes back with its scene, in `UISceneSession.userInfo`. An isolated test run keeps it in the test defaults
/// instead, so a test never changes what the user's windows restore.
///
/// It is also the one place that reads the app's scene sessions and destroys one, so a window a test opened never comes back in the user's
/// app (`isTestSession`).
public enum SceneState {
    public static func string(forKey key: String, in session: UISceneSession) -> String? {
        if TestIsolation.isActive { return TestIsolation.defaults.string(forKey: isolatedKey(key, session)) }
        return session.userInfo?[key] as? String
    }

    public static func set(_ value: String, forKey key: String, in session: UISceneSession) {
        if TestIsolation.isActive {
            TestIsolation.defaults.set(value, forKey: isolatedKey(key, session))
            return
        }
        var info = session.userInfo ?? [:]
        info[key] = value
        session.userInfo = info
    }

    private static func isolatedKey(_ key: String, _ session: UISceneSession) -> String {
        "\(key).\(session.persistentIdentifier)"
    }

    // MARK: Sessions

    public static func valuesOfOpenSessions(forKey key: String) -> Set<String> {
        Set(UIApplication.shared.openSessions.compactMap { string(forKey: key, in: $0) })
    }

    public static var openSessions: Set<UISceneSession> { UIApplication.shared.openSessions }

    /// So the next normal launch destroys the session. Only sessions made for Plain's own new-window request are marked, never the user's,
    /// which the system reconnects for a test run.
    static func markTestSession(_ session: UISceneSession) {
        guard TestIsolation.isActive else { return }
        var info = session.userInfo ?? [:]
        info[testSessionKey] = true
        session.userInfo = info
    }

    public static func isTestSession(_ session: UISceneSession) -> Bool {
        !TestIsolation.isActive && session.userInfo?[testSessionKey] as? Bool == true
    }

    public static func destroyTestSessions() {
        for session in UIApplication.shared.openSessions where isTestSession(session) { destroy(session) }
    }

    public static func destroy(_ session: UISceneSession) {
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
    }

    /// `isNewWindow`: for Plain's new-window request, which in an isolated run makes the session the test's.
    public static func sessionDidConnect(_ session: UISceneSession, isNewWindow: Bool) {
        if isNewWindow { markTestSession(session) }
    }

    private static let testSessionKey = "plain.testSession"
}
#endif
