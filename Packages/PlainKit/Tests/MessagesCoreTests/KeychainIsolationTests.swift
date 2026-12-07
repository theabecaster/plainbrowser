import BrowserCore
import Foundation
@testable import MessagesCore
import Testing

#if canImport(Security)
/// An isolated test run never reaches the owner's Keychain (scripts/lib/check-isolation.zsh, rule 4).
@Suite struct KeychainIsolationTests {
    let config = KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared")

    @Test func isolatedRunGetsTheInMemoryStore() throws {
        let store = KeychainSecretStore.make(configuration: config, process: .app, isolated: true)
        #expect(store is InMemorySecretStore)
        try store.write(.session, Data(repeating: 7, count: 32))
        #expect(try store.read(.session) == Data(repeating: 7, count: 32))
    }

    @Test func normalRunGetsTheKeychainStore() {
        #expect(KeychainSecretStore.make(configuration: config, process: .app, isolated: false) is KeychainSecretStore)
    }

    @Test func defaultFollowsTestIsolation() {
        let store = KeychainSecretStore.make(configuration: config, process: .app)
        #expect((store is InMemorySecretStore) == TestIsolation.isActive)
    }
}
#endif
