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
    /// Throws when a presence check fails (never treats an unreadable path as absent, which would
    /// classify an update as a fresh install and wipe device Keychain items).
    private func hasInstallFiles() throws -> Bool {
        guard let directory else { return false }
        for name in ["session.json", "messages.sqlite"] {
            if try FileRead.exists(at: directory.appending(path: name)) {
                return true
            }
        }
        return false
    }

    /// Throws while the deleted install's items cannot be handed on: nothing of this install reads
    /// or writes a secret until then, so a sign-in never writes over the old session's token before
    /// the vault has it (review rx-adv5). Each later use tries again; the person sees the step that
    /// needed it fail with its usual line ("Couldn't sign in. Try again.") and tries again.
    private func checkInstall() throws {
        try Self.lock.withLock {
            guard !defaults.bool(forKey: Self.installedKey) else { return }
            // An update from a build before the mark: the session and keys are this install's.
            if try hasInstallFiles() {
                defaults.set(true, forKey: Self.installedKey)
                return
            }
            // Only marked once the items are gone: a failure tries again next time.
            // The sweep first (reset-extra-inventory.md, step S6): the deleted install's session
            // token, its check credential and every pending sign-out's token, found by their items
            // (the list that named those was in the deleted folder), go into the vault to ask
            // about. Whose they were is the server's to say. Nothing below goes without it.
            let vault = ResetProofVault(base)
            try vault.sweep(holder: { _ in .none }, liveSession: false, nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
            try listPendingSignOuts()
            // A "Sign in again" check credential belongs to the deleted install's data; the vault
            // holds its token, and the vault's items stay.
            try vault.releaseCheck()
            try base.deleteDeviceItems()
            // The deleted install's own copy of an account key, where nothing needs it: a
            // key a scan brought leaves a borrowed phone with nothing. A key only this
            // phone holds stays for that account's next sign-in here (protocol §6A rule 6).
            for account in try base.localAccountKeyAccounts() { try base.dropSettledLocalCopy(account) }
            defaults.set(true, forKey: Self.installedKey)
        }
    }

    /// The deleted install's session token and pending sign-outs, listed again as pending sign-outs
    /// to be finished: the old session becomes one, and the tokens of the old ones are found by
    /// their items (review rx-code15/rx-adv15). The sweep kept each in the vault already. Without
    /// a folder to list them in (tests without one) the vault alone keeps them.
    private func listPendingSignOuts() throws {
        guard let directory else { return }
        var ids = try PendingSignOuts.readChecked(in: directory, secrets: base)
        if let raw = try base.readThreeWay(.session).valueOrAbsent() {
            guard let id = PendingSignOuts.id(of: raw) else { throw SecretStoreError.badLength }
            try base.write(.signOutToken(id), raw)
            if !ids.contains(id) { ids.append(id) }
        }
        for id in try base.readSignOutTokenIDsThreeWay().valueOrAbsent() ?? [] where !ids.contains(id) {
            // Require valid 32-byte token bytes matching the listed id; anything else stays unreadable.
            guard let raw = try base.readThreeWay(.signOutToken(id)).valueOrAbsent(),
                  raw.count == 32,
                  PendingSignOuts.id(of: raw) == id
            else {
                throw SecretStoreError.badLength
            }
            ids.append(id)
        }
        try PendingSignOuts.write(ids, in: directory)
    }

    func read(_ item: SecretItem) throws -> Data? {
        try checkInstall()
        return try base.read(item)
    }

    func write(_ item: SecretItem, _ value: Data) throws {
        try checkInstall()
        try base.write(item, value)
    }

    func delete(_ item: SecretItem) throws {
        try checkInstall()
        try base.delete(item)
    }

    func prekeyIDs() throws -> [ID16] {
        try checkInstall()
        return try base.prekeyIDs()
    }

    func syncedAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        try checkInstall()
        return try base.syncedAccountKeyIDs(account)
    }

    func localAccountKeyAccounts() throws -> [ID16] {
        try checkInstall()
        return try base.localAccountKeyAccounts()
    }

    func keptAccountKeyIDs(_ account: ID16) throws -> [Bytes32] {
        try checkInstall()
        return try base.keptAccountKeyIDs(account)
    }

    /// Reset proofs stay through a reinstall: they say this phone was the account's before a
    /// run of Start Freshes, which a reinstall does not change (auth §7.8).
    func resetProofNames() throws -> [ResetProofName] {
        try checkInstall()
        return try base.resetProofNames()
    }

    /// Pending sign-outs stay through a reinstall: their tokens are the way to finish them, and
    /// may be a reset proof's only copy (`keepPendingSignOuts`).
    func signOutTokenIDs() throws -> [ID16] {
        try checkInstall()
        return try base.signOutTokenIDs()
    }

    func deleteDeviceItems() throws {
        try checkInstall()
        try base.deleteDeviceItems()
    }
}
