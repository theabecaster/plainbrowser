import BrowserCore
import Foundation
import MessagesCore

extension MessagesService {
    /// The real Messages: the store, the network client and the sync loops, against the server
    /// this build belongs to (`FixedChoices.MessagesServer`: Plain Dev and Debug builds use dev,
    /// the TestFlight and App Store app uses prod).
    ///
    /// Nothing runs until the first observer reads it and `setActive(true)` is called: no disk,
    /// no Keychain and no network at launch. Make one per process, after the first frame.
    ///
    /// - The Keychain groups and the App Group folder come from the Info.plist
    ///   (`PlainKeychainGroup`, `PlainAppGroup`), as for the extensions.
    /// - In a test-isolated run the Keychain is replaced by memory and the files live under
    ///   `TestIsolation`'s folder, so a UI test never touches the owner's account.
    /// - `countdownLabelShortener`: shortens a long countdown message for its Live Activity on
    ///   this device (the app passes Apple's on-device model); nil cuts it at a word.
    public static func live(bundle: Bundle = .main, countdownLabelShortener: (any CountdownLabelShortening)? = nil) -> MessagesService {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let server = FixedChoices.MessagesServer.resolve(bundleID: bundle.bundleIdentifier, isDebugBuild: debug)
        let bundleID = bundle.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser"
        let shared = MessagesSharedEnvironment.current(bundle: bundle, api: server.apiBaseURL, bundlePrefix: bundleID)
        let secrets = liveSecretStore(bundle: bundle, server: server)
        let directory = liveDirectory(server: server)
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        // Debug builds only carry the dev sign-in secret (project.yml, PlainDevAuthSecret).
        let secret = ProcessInfo.processInfo.environment["PLAIN_DEV_AUTH_SECRET"]
            ?? bundle.object(forInfoDictionaryKey: "PlainDevAuthSecret") as? String
        var configuration = MessagesEngineConfiguration(
            server: server, directory: directory,
            clientHeader: "ios/\(build)/\(MessagesRules.protocolVersion)", secrets: secrets, transport: Self.liveTransport(),
            devAuthSecret: server == .dev ? secret.flatMap { $0.isEmpty ? nil : $0 } : nil
        )
        configuration.shared = shared?.files
        configuration.trustNotification = shared?.trustNotification
        let anchor = FixedChoices.plainTeam(for: server)
        configuration.plainTeam = anchor.flatMap { ID16(uuidString: $0.accountID) }
        configuration.plainTeamKey = anchor.flatMap { Base64URL.decode($0.accountKey) }
        configuration.countdownLabelShortener = countdownLabelShortener
        let engine = MessagesEngine(configuration)
        let service = MessagesService(backend: engine)
        service.plainTeamAnchor = anchor
        service.teamHelpDirectory = directory.appending(path: "PlainTeam", directoryHint: .isDirectory)
        return service
    }

    /// URLSession; in Debug under `-PlainOfflineSwitch`, behind the offline switch (`DebugNetwork`).
    nonisolated static func liveTransport() -> any MessagesTransport {
        #if DEBUG
        if DebugNetwork.isSwitchOn { return DebugOfflineTransport(base: URLSessionTransport()) }
        #endif
        return URLSessionTransport()
    }

    /// The app's Keychain store for this build's server, alone: what `live` reads its secrets
    /// from, for readers that need no engine (the update intro's check). Making it touches nothing.
    nonisolated static func liveSecretStore(bundle: Bundle, server: FixedChoices.MessagesServer) -> any SecretStore {
        let bundleID = bundle.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser"
        // The same Keychain groups, service and App Group folder as the extensions use
        // (`MessagesSharedEnvironment`), so they read this app's token, keys and snapshot; the
        // update intro's eligibility check reads through this same store.
        let shared = MessagesSharedEnvironment.current(bundle: bundle, api: server.apiBaseURL, bundlePrefix: bundleID)
        let group = bundle.object(forInfoDictionaryKey: MessagesSharedEnvironment.Key.keychainGroup) as? String ?? ""
        let keychain = shared?.keychain ?? KeychainConfiguration(
            bundlePrefix: bundleID, appGroup: MessagesSharedEnvironment.appKeychainGroup(shared: group, bundlePrefix: bundleID), sharedGroup: group
        )
        return FreshInstallSecrets(KeychainSecretStore.make(configuration: keychain, process: .app), directory: liveDirectory(server: server))
    }

    /// Messages' folder for this build's server: `Application Support/<storeName>`, or the test
    /// run's own folder in an isolated run.
    nonisolated static func liveDirectory(server: FixedChoices.MessagesServer) -> URL {
        let root: URL
        if TestIsolation.isActive {
            // Fails closed: an isolated run never falls through to the owner's folder.
            root = TestIsolation.folder("Messages")
                ?? FileManager.default.temporaryDirectory.appending(path: "PlainIsolatedMessages", directoryHint: .isDirectory)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        return root.appending(path: server.storeName, directoryHint: .isDirectory)
    }
}
