import BrowserCore
import Foundation
import MessagesCore

extension MessagesService {
    /// The real Messages, against the server this build belongs to (`FixedChoices.MessagesServer`).
    ///
    /// Nothing runs until the first observer reads it and `setActive(true)` is called: no disk, no
    /// Keychain and no network at launch. Make one per process, after the first frame. In a
    /// test-isolated run the Keychain is replaced by memory and the files live under
    /// `TestIsolation`'s folder.
    ///
    /// `countdownLabelShortener`: shortens a long countdown message for its Live Activity; nil cuts
    /// it at a word.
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
        configuration.networkReturns = { NetworkRoute.returns() }
        let engine = MessagesEngine(configuration)
        let service = MessagesService(backend: engine)
        service.plainTeamAnchor = anchor
        service.teamHelpDirectory = directory.appending(path: "PlainTeam", directoryHint: .isDirectory)
        return service
    }

    nonisolated static func liveTransport() -> any MessagesTransport {
        #if DEBUG
        if DebugNetwork.isSwitchOn { return DebugOfflineTransport(base: URLSessionTransport()) }
        #endif
        return URLSessionTransport()
    }

    /// The app's Keychain store for this build's server, for readers that need no engine. Making it
    /// touches nothing.
    nonisolated static func liveSecretStore(bundle: Bundle, server: FixedChoices.MessagesServer) -> any SecretStore {
        let bundleID = bundle.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser"
        // The same Keychain groups, service and App Group folder as the extensions, so they read
        // this app's token, keys and snapshot.
        let shared = MessagesSharedEnvironment.current(bundle: bundle, api: server.apiBaseURL, bundlePrefix: bundleID)
        let group = bundle.object(forInfoDictionaryKey: MessagesSharedEnvironment.Key.keychainGroup) as? String ?? ""
        let keychain = shared?.keychain ?? KeychainConfiguration(
            bundlePrefix: bundleID, appGroup: MessagesSharedEnvironment.appKeychainGroup(shared: group, bundlePrefix: bundleID), sharedGroup: group
        )
        return FreshInstallSecrets(KeychainSecretStore.make(configuration: keychain, process: .app), directory: liveDirectory(server: server))
    }

    nonisolated static func liveDirectory(server: FixedChoices.MessagesServer) -> URL {
        let root: URL
        if TestIsolation.isActive {
            // Fails closed: an isolated run never falls through to the real folder.
            root = TestIsolation.folder("Messages")
                ?? FileManager.default.temporaryDirectory.appending(path: "PlainIsolatedMessages", directoryHint: .isDirectory)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        return root.appending(path: server.storeName, directoryHint: .isDirectory)
    }
}
