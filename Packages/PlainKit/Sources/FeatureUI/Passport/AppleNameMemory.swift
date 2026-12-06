import BrowserCore
import Foundation

/// The name Sign in with Apple shares, kept until the profile has it.
///
/// Apple sends the person's name only the first time they sign in to this app with that Apple
/// Account; every later sign-in carries none (owner, 2026-12-05: signed in with Apple and the
/// profile came up empty). A first sign-in that failed, a Not Now on the profile, or a restart
/// before it was saved would lose the name for good, so it is kept here, keyed by Apple's id
/// for the person, and forgotten once the profile is saved.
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

    // MARK: The profile's name, by account

    /// The name an account's profile is waiting for, between the sign-in and the profile saved.
    ///
    /// The Apple credential is gone once the sign-in returns, and the profile can be left at
    /// many points: Not Now on the intro's profile, the sheet swiped away, the app killed, a
    /// username saved while the account's keys were still being made (the name is sent only
    /// once they are). Every later Passport finds the account, not the credential, so the name
    /// is kept by account too, and saved by the next Passport that sees the account ready with
    /// no name (owner, 2026-12-05: signed in with Apple, the Passport later had no name).
    static let accountPrefix = "PlainProfileName."

    static func remember(_ name: String, account: String, defaults: UserDefaults = TestIsolation.defaults) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty else { return }
        if trimmed.isEmpty {
            defaults.removeObject(forKey: accountPrefix + account)
        } else {
            defaults.set(trimmed, forKey: accountPrefix + account)
        }
    }

    static func name(account: String, defaults: UserDefaults = TestIsolation.defaults) -> String? {
        guard let name = defaults.string(forKey: accountPrefix + account), !name.isEmpty else { return nil }
        return name
    }

    static func forget(account: String, defaults: UserDefaults = TestIsolation.defaults) {
        defaults.removeObject(forKey: accountPrefix + account)
    }

    // MARK: Between Apple's sheet and the account

    /// The name from Apple's sheet, before the server has said which account it is: a
    /// Passport opened meanwhile (a link cut the intro while the sign-in was out) meets the
    /// account first and takes the name from here, and so does the first Passport after a
    /// restart that cut the sign-in before its account was known. A new Apple sheet, a failed
    /// sign-in or an email sign-in clears it; `pendingLife` at most. The profile
    /// shows it in an editable field, never sends it unseen.
    static let pendingKey = "PlainProfileName.pending"
    static let pendingLife: TimeInterval = 86_400

    static func clearPending(defaults: UserDefaults = TestIsolation.defaults) {
        defaults.removeObject(forKey: pendingKey)
    }

    static func rememberPending(_ name: String, now: Date = Date(), defaults: UserDefaults = TestIsolation.defaults) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        defaults.set([trimmed, String(now.timeIntervalSince1970)], forKey: pendingKey)
    }

    /// The pending name, bound to `account` (kept by it from now on) and gone from here.
    static func takePending(for account: String, now: Date = Date(), defaults: UserDefaults = TestIsolation.defaults) -> String? {
        guard let saved = defaults.stringArray(forKey: pendingKey) else { return nil }
        defaults.removeObject(forKey: pendingKey)
        guard saved.count == 2, let at = TimeInterval(saved[1]), now.timeIntervalSince1970 - at < pendingLife, !saved[0].isEmpty
        else { return nil }
        remember(saved[0], account: account, defaults: defaults)
        return saved[0]
    }
}
