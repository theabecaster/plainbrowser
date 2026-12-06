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
}
