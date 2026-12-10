import Foundation
@testable import MessagesCore
import Testing

/// The device-only copy of the account key (key-recovery-design §7.3).
@Suite struct LocalAccountKeyTests {
    let account = ID16.random()

    @Test func aJoinedKeyNeverSyncsAndIsAppOnly() throws {
        for item in [SecretItem.localAccountKey(account), .replacedAccountKey(account)] {
            #expect(!item.synchronizable)
            #expect(item.group == .appOnly)
            #expect(item.accessibility == .whenUnlockedThisDeviceOnly)
        }
        let store = InMemorySecretStore()
        let key = AccountKey()
        try store.storeJoined(key, account: account)
        let local = try #require(try store.localAccountKey(account))
        #expect(local.key.publicKey == key.publicKey)
        #expect(local.provenance == .joined)
        // The iCloud slot is untouched.
        #expect(try store.accountKeys(account).isEmpty)
        // An extension never reads it.
        #expect(throws: SecretStoreError.appOnly) { try store.view(as: .appExtension).read(.localAccountKey(account)) }
    }

    @Test func aMadeKeyRemembersWhatItReplacedAndAJoinForgetsIt() throws {
        let store = InMemorySecretStore()
        let old = AccountKey(), made = AccountKey()
        try store.storeMade(made, replacing: old.publicKey, account: account)
        #expect(try store.localAccountKey(account)?.provenance == .made(replaced: old.publicKey))
        try store.storeJoined(AccountKey(), account: account)
        #expect(try store.localAccountKey(account)?.provenance == .joined)
    }

    @Test func deleteAccountTakesItAndSignOutLeavesItToTheEngine() throws {
        let store = InMemorySecretStore()
        try store.storeMade(AccountKey(), replacing: AccountKey().publicKey, account: account)
        // Sign Out's device sweep is the shared group's; the engine deletes this copy itself.
        try store.deleteDeviceItems()
        #expect(try store.localAccountKey(account) != nil)
        try store.deleteEverything(account: account)
        #expect(try store.localAccountKey(account) == nil)
        #expect(try store.read(.replacedAccountKey(account)) == nil)
    }
}
