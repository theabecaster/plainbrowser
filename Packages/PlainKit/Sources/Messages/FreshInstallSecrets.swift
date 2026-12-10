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
/// the person's other devices; signing in again brings the account back. This device's own copy
/// of a key goes too where nothing needs it (a key a scan brought; one made here that iCloud
/// Keychain holds); a key only this phone holds stays for the account's next sign-in here.
///
/// The deleted install's session is not dropped: its token becomes a pending sign-out, which the
/// engine confirms with the server at the next start, before any enrollment. The old device entry
/// then reads as signed out, and the new enrollment removes it; without that it stayed for about
/// 35 days and could fill the account's device list ("too many devices"; review, account minors).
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
                try keepOldSession()
                // A "Sign in again" check credential belongs to the deleted install's data. Never
                // a proof's only copy (`ResetProofVault`): the vault's items stay.
                try ResetProofVault(base).dropCheck()
                try base.deleteDeviceItems()
                // The deleted install's own copy of an account key, where nothing needs it: a
                // key a scan brought leaves a borrowed phone with nothing. A key only this
                // phone holds stays for that account's next sign-in here (protocol §6A rule 6).
                for account in try base.localAccountKeyAccounts() { try base.dropSettledLocalCopy(account) }
                defaults.set(true, forKey: Self.installedKey)
            } catch {}
        }
    }

    /// The deleted install's session token, kept as a pending sign-out (above). Without a folder
    /// to list it in (tests without one) it is left to the deletion.
    private func keepOldSession() throws {
        guard let directory, let raw = try base.read(.session), let id = PendingSignOuts.id(of: raw) else { return }
        try base.write(.signOutToken(id), raw)
        var ids = PendingSignOuts.read(in: directory)
        if !ids.contains(id) { ids.append(id) }
        try PendingSignOuts.write(ids, in: directory)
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

    func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        checkInstall()
        return try base.syncedAccountKeyIDs(account)
    }

    func localAccountKeyAccounts() throws -> [ID16] {
        checkInstall()
        return try base.localAccountKeyAccounts()
    }

    func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        checkInstall()
        return try base.keptAccountKeyIDs(account)
    }

    /// Reset proofs stay through a reinstall: they say this phone was the account's before a
    /// run of Start Freshes, which a reinstall does not change (auth §7.8).
    func resetProofNames() throws -> [ResetProofName] {
        checkInstall()
        return try base.resetProofNames()
    }

    func deleteDeviceItems() throws {
        checkInstall()
        try base.deleteDeviceItems()
    }
}
