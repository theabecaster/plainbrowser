import BrowserCore
import Foundation
import MessagesCore

/// Makes a new install of Plain start signed out of Messages, though Keychain items outlive the
/// app.
///
/// The first time this install reads its secrets, with no mark in the app's own defaults, it
/// deletes this device's items: the session, the device key, the prekeys. Never the account key,
/// which iCloud Keychain keeps for the person's other devices. This device's own copy of a key goes
/// too where nothing needs it; a key only this phone holds stays for the account's next sign-in
/// here.
///
/// The deleted install's session token becomes a pending sign-out, which the engine confirms with
/// the server before any enrollment; otherwise the old device entry would fill the account's device
/// list.
///
/// An update from a build without the mark is not a new install: Messages' own files in Application
/// Support mean this install was already signed in, so the mark is set and nothing is deleted.
///
/// Call it off the main thread.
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

    /// Whether an earlier build of this install left its session file or store. Throws when a check
    /// fails: an unreadable path taken for absent would class an update as a fresh install and wipe
    /// its keys.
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
    /// the vault has it. Each later use tries again.
    private func checkInstall() throws {
        try Self.lock.withLock {
            guard !defaults.bool(forKey: Self.installedKey) else { return }
            // An update from a build before the mark: the session and keys are this install's.
            if try hasInstallFiles() {
                defaults.set(true, forKey: Self.installedKey)
                return
            }
            // Marked only once the items are gone: a failure tries again next time. The sweep comes
            // first: the deleted install's session token, its check credential and every pending
            // sign-out's token go into the vault to ask the server about. Nothing below goes
            // without it.
            let vault = ResetProofVault(base)
            try vault.sweep(holder: { _ in .none }, liveSession: false, nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
            try listPendingSignOuts()
            // The vault holds the check credential's token, and the vault's items stay.
            try vault.releaseCheck()
            try base.deleteDeviceItems()
            // A key a scan brought leaves a borrowed phone with nothing. A key only this phone
            // holds stays for that account's next sign-in here (protocol §6A rule 6).
            for account in try base.localAccountKeyAccounts() { try base.dropSettledLocalCopy(account) }
            defaults.set(true, forKey: Self.installedKey)
        }
    }

    /// Lists the deleted install's session token and its old sign-outs' tokens as pending sign-outs
    /// to be finished. Without a folder to list them in, the vault alone keeps them.
    private func listPendingSignOuts() throws {
        guard let directory else { return }
        var ids = try PendingSignOuts.readChecked(in: directory, secrets: base)
        if let raw = try base.readThreeWay(.session).valueOrAbsent() {
            guard let id = PendingSignOuts.id(of: raw) else { throw SecretStoreError.badLength }
            try base.write(.signOutToken(id), raw)
            if !ids.contains(id) { ids.append(id) }
        }
        for id in try base.readSignOutTokenIDsThreeWay().valueOrAbsent() ?? [] where !ids.contains(id) {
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

    /// Reset proofs stay through a reinstall: they say this phone was the account's before a run of
    /// Start Freshes (auth §7.8).
    func resetProofNames() throws -> [ResetProofName] {
        try checkInstall()
        return try base.resetProofNames()
    }

    /// Pending sign-outs stay through a reinstall: their tokens are the way to finish them, and may
    /// be a reset proof's only copy.
    func signOutTokenIDs() throws -> [ID16] {
        try checkInstall()
        return try base.signOutTokenIDs()
    }

    func deleteDeviceItems() throws {
        try checkInstall()
        try base.deleteDeviceItems()
    }
}
