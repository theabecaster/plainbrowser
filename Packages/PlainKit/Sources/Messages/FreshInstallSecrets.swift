import BrowserCore
import Foundation
import MessagesCore

/// A new install of Plain starts signed out of Messages.
///
/// Keychain items outlive the app: deleting Plain and installing it again found the old
/// session and a half-made account, so the "fresh" install opened on someone's leftover
/// Passport (owner, 2026-12-05). The first time this install reads its secrets, with no mark
/// in the app's own defaults (which go with the app), it deletes this device's items: the
/// session, the device key, the prekeys. Never the account key, which iCloud Keychain keeps for
/// the person's other devices; signing in again brings the account back.
///
/// An update is not a new install (review M9): a build from before the mark existed has no mark
/// either, but it has Messages' own files (the session file or the store) in Application
/// Support, which goes with the app. Those files mean this install was already signed in: the
/// mark is set and nothing is deleted.
///
/// Off the main thread: the engine and the update intro's check read secrets there.
nonisolated final class FreshInstallSecrets: SecretStore, @unchecked Sendable {
    static let installedKey = "PlainMessagesInstalled"
    /// One check per process, whichever store reads first.
    private static let lock = NSLock()

    private let base: any SecretStore
    private let defaults: UserDefaults
    /// Messages' folder in Application Support; nil when there is none to look at (tests).
    private let directory: URL?

    init(_ base: any SecretStore, defaults: UserDefaults = TestIsolation.defaults, directory: URL? = nil) {
        self.base = base
        self.defaults = defaults
        self.directory = directory
    }

    /// The files an earlier build of this install left: the session file or the store.
    private var hasInstallFiles: Bool {
        guard let directory else { return false }
        return ["session.json", "messages.sqlite"].contains {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }

    private func checkInstall() {
        Self.lock.withLock {
            guard !defaults.bool(forKey: Self.installedKey) else { return }
            // An update from a build before the mark: the session and keys are this install's.
            if hasInstallFiles {
                defaults.set(true, forKey: Self.installedKey)
                return
            }
            // Only marked once the items are gone: a failure tries again next time.
            do {
                try base.deleteDeviceItems()
                defaults.set(true, forKey: Self.installedKey)
            } catch {}
        }
    }

    func read(_ item: SecretItem) throws -> Data? {
        checkInstall()
        return try base.read(item)
    }

    func write(_ item: SecretItem, _ value: Data) throws {
        checkInstall()
        try base.write(item, value)
    }

    func delete(_ item: SecretItem) throws {
        checkInstall()
        try base.delete(item)
    }

    func prekeyIDs() throws -> [ID16] {
        checkInstall()
        return try base.prekeyIDs()
    }

    func deleteDeviceItems() throws {
        checkInstall()
        try base.deleteDeviceItems()
    }
}
