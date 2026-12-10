import Foundation
@testable import MessagesCore
import Testing

/// The device-only copy of the account key (key-recovery-design §7.3).
@Suite struct LocalAccountKeyTests {
    let account = ID16.random()

    @Test func aJoinedKeyNeverSyncsAndIsAppOnly() throws {
        for item in [SecretItem.localAccountKey(account), .replacedAccountKey(account), .madeAccountKeyID(account)] {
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

    /// Start Fresh over a key a scan brought, interrupted between its writes (the marker
    /// written, the new seed not yet): the copy still reads as the joined key it is, so Sign
    /// Out drops it from a borrowed phone.
    @Test func anInterruptedMadeWriteNeverMarksTheJoinedKeyMade() throws {
        let store = InMemorySecretStore()
        let joined = AccountKey(), made = AccountKey()
        try store.storeJoined(joined, account: account)
        try store.write(.replacedAccountKey(account), joined.publicKey.raw)
        try store.write(.madeAccountKeyID(account), made.publicKey.raw)
        let local = try #require(try store.localAccountKey(account))
        #expect(local.key == joined)
        #expect(local.provenance == .joined)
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
        #expect(try store.read(.madeAccountKeyID(account)) == nil)
    }
}
