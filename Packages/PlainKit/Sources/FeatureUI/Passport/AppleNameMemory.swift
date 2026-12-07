import BrowserCore
import Foundation

/// The name Sign in with Apple shares, kept until a sign-in carries it to the engine.
///
/// Apple sends the person's name only the first time they sign in to this app with that Apple
/// Account; every later sign-in carries none (owner, 2026-12-05: signed in with Apple and the
/// profile came up empty). Once a sign-in works, the engine keeps the name with the session and
/// saves it to the account (protocol §9A), so this holds it only across a sign-in that failed
/// before any account existed, keyed by Apple's id for the person.
///
/// In the app's own defaults (`TestIsolation.defaults`), so deleting Plain deletes it.
nonisolated enum AppleNameMemory {
    static let prefix = "PlainAppleName."

    /// The credential with its name: Apple's when it sent one (and remembered), else the
    /// remembered one.
    static func fill(_ credential: AppleCredential, defaults: UserDefaults = TestIsolation.defaults) -> AppleCredential {
        guard !credential.user.isEmpty else { return credential }
        let key = prefix + credential.user
        let given = credential.givenName.flatMap { $0.isEmpty ? nil : $0 }
        let family = credential.familyName.flatMap { $0.isEmpty ? nil : $0 }
        if given != nil || family != nil {
            defaults.set([given ?? "", family ?? ""], forKey: key)
            return credential
        }
        guard let saved = defaults.stringArray(forKey: key), saved.count == 2 else { return credential }
        var filled = credential
        filled.givenName = saved[0].isEmpty ? nil : saved[0]
        filled.familyName = saved[1].isEmpty ? nil : saved[1]
        return filled
    }

    static func forget(user: String, defaults: UserDefaults = TestIsolation.defaults) {
        defaults.removeObject(forKey: prefix + user)
    }
}
