import BrowserCore
import Foundation
import MessagesCore

// Lane msg-update-intro: what the Messages update intro's check reads (docs/research/
// messages-update-intro.md §1.2), from the same Keychain store `live` uses, with no engine: no
// store opened, no network, nothing written.
extension MessagesService {
    /// Keychain reads for the update intro. Each returns true (present), false (absent) or nil
    /// (unreadable now: locked, an error). Call them off the main thread. An isolated test run
    /// reads its in-memory store, which starts empty.
    public struct UpdateIntroReads: Sendable {
        /// A session token (unbound or bound) or an enrolled device's key.
        public let session: @Sendable () -> Bool?
        /// An account key, this device's or one synced from another device.
        public let accountKey: @Sendable () -> Bool?
    }

    public nonisolated static func updateIntroReads(bundle: Bundle = .main) -> UpdateIntroReads {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let server = FixedChoices.MessagesServer.resolve(bundleID: bundle.bundleIdentifier, isDebugBuild: debug)
        let store = liveSecretStore(bundle: bundle, server: server)
        return UpdateIntroReads(
            session: {
                do { return try store.read(.session) != nil || store.read(.deviceKey) != nil } catch { return nil }
            },
            accountKey: {
                #if canImport(Security)
                guard let keychain = store as? KeychainSecretStore else { return false }
                do { return try keychain.hasAccountKey() } catch { return nil }
                #else
                return false
                #endif
            }
        )
    }

    /// Signed in on this device (any state with an account): the update intro's `stillDue`.
    public var hasSession: Bool { account.account != nil }
}
