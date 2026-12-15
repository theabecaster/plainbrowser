import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A new install starts signed out: the device's items go once, the account key stays.
struct FreshInstallSecretsTests {
    private func defaults() -> UserDefaults {
        let name = "FreshInstallSecretsTests.\(UUID().uuidString)"
        let made = UserDefaults(suiteName: name)!
        made.removePersistentDomain(forName: name)
        return made
    }

    @Test func aNewInstallDropsTheLeftoverSessionOnce() throws {
        let base = InMemorySecretStore()
        let account = ID16.random()
        try base.write(.session, Data(repeating: 7, count: 32))
        try base.write(.accountKey(account), Data(repeating: 1, count: 32))
        let defaults = defaults()

        let store = FreshInstallSecrets(base, defaults: defaults)
        #expect(try store.read(.session) == nil)
        #expect(try store.read(.accountKey(account)) != nil)

        // Signed in on this install: kept from here on, by any store.
        try store.write(.session, Data(repeating: 9, count: 32))
        #expect(try FreshInstallSecrets(base, defaults: defaults).read(.session) == Data(repeating: 9, count: 32))
    }

    /// The deleted install's own copies of account keys: a key a scan brought goes, as does one
    /// made here that iCloud Keychain holds; one made here that only this phone holds stays for
    /// the account's next sign-in, and so does a Start Fresh's pending key.
    @Test func aNewInstallDropsOnlySettledCopiesOfAccountKeys() throws {
        let base = InMemorySecretStore()
        let (joined, synced, unsynced) = (ID16.random(), ID16.random(), ID16.random())
        let old = AccountKey().publicKey
        try base.storeJoined(AccountKey(), account: joined)
        let syncedKey = AccountKey()
        try base.storeMade(syncedKey, replacing: old, account: synced)
        try base.store(syncedKey, account: synced)
        try base.storeMade(AccountKey(), replacing: old, account: unsynced)
        let pending = Data(repeating: 5, count: 32)
        try base.write(.pendingAccountKey(unsynced), pending)

        let store = FreshInstallSecrets(base, defaults: defaults())
        #expect(try store.localAccountKey(joined) == nil)
        #expect(try store.localAccountKey(synced) == nil)
        #expect(try store.accountKey(synced, signing: syncedKey.publicKey) != nil)
        #expect(try store.localAccountKey(unsynced) != nil)
        #expect(try store.read(.pendingAccountKey(unsynced)) == pending)
    }

    /// An update from a build before the mark (review M9): Messages' files are there, so the
    /// session and keys are this install's. Marked, nothing deleted.
    @Test func anUpdateKeepsItsSessionAndKeys() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{}".utf8).write(to: directory.appending(path: "session.json"))
        let base = InMemorySecretStore()
        try base.write(.session, Data(repeating: 7, count: 32))
        try base.write(.deviceKey, Data(repeating: 3, count: 32))
        let defaults = defaults()

        let store = FreshInstallSecrets(base, defaults: defaults, directory: directory)
        #expect(try store.read(.session) == Data(repeating: 7, count: 32))
        #expect(try store.read(.deviceKey) == Data(repeating: 3, count: 32))
        #expect(defaults.bool(forKey: FreshInstallSecrets.installedKey))
    }

    /// The deleted install's session becomes a pending sign-out (account minors: no ghost entry).
    @Test func aNewInstallKeepsTheOldSessionAsAPendingSignOut() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-fresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = InMemorySecretStore()
        let old = Data(repeating: 7, count: 32)
        try base.write(.session, old)
        try base.write(.endedSession, Data(repeating: 8, count: 32))

        let store = FreshInstallSecrets(base, defaults: defaults(), directory: directory)
        #expect(try store.read(.session) == nil)
        #expect(try store.read(.endedSession) == nil)
        let id = try #require(PendingSignOuts.id(of: old))
        #expect(try PendingSignOuts.readChecked(in: directory) == [id])
        #expect(try base.read(.signOutToken(id)) == old)
    }
}
