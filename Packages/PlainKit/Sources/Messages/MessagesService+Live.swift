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
    /// - `keychainGroup`: the shared Keychain access group, the Info.plist value
    ///   `PlainKeychainGroup` (`<TeamID>.dev.abrahamgonzalez.plainbrowser[.dev].shared`).
    /// - In a test-isolated run the Keychain is replaced by memory and the files live under
    ///   `TestIsolation`'s folder, so a UI test never touches the owner's account.
    public static func live(bundle: Bundle = .main) -> MessagesService {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let server = FixedChoices.MessagesServer.resolve(bundleID: bundle.bundleIdentifier, isDebugBuild: debug)
        let bundleID = bundle.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser"
        let secrets = liveSecretStore(bundle: bundle, server: server)
        let root: URL
        if TestIsolation.isActive {
            // Fails closed: an isolated run never falls through to the owner's folder.
            root = TestIsolation.folder("Messages")
                ?? FileManager.default.temporaryDirectory.appending(path: "PlainIsolatedMessages", directoryHint: .isDirectory)
        } else {
            root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        }
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        // Debug builds only carry the dev sign-in secret (project.yml, PlainDevAuthSecret).
        let secret = ProcessInfo.processInfo.environment["PLAIN_DEV_AUTH_SECRET"]
            ?? bundle.object(forInfoDictionaryKey: "PlainDevAuthSecret") as? String
        let engine = MessagesEngine(MessagesEngineConfiguration(
            server: server, directory: root.appending(path: server.storeName, directoryHint: .isDirectory),
            clientHeader: "ios/\(build)/\(MessagesRules.protocolVersion)", secrets: secrets, transport: URLSessionTransport(),
            devAuthSecret: server == .dev ? secret.flatMap { $0.isEmpty ? nil : $0 } : nil
        ))
        return MessagesService(backend: engine)
    }

    /// The app's Keychain store for this build's server, alone: what `live` reads its secrets
    /// from, for readers that need no engine (the update intro's check). Making it touches nothing.
    nonisolated static func liveSecretStore(bundle: Bundle, server: FixedChoices.MessagesServer) -> any SecretStore {
        let bundleID = bundle.bundleIdentifier ?? "dev.abrahamgonzalez.plainbrowser"
        let group = bundle.object(forInfoDictionaryKey: "PlainKeychainGroup") as? String ?? ""
        // The team prefix of the shared group also names the app's own group (its application
        // identifier), which holds the account key where no extension can read it.
        let prefix = group.split(separator: ".", maxSplits: 1).first.map { String($0) + "." } ?? ""
        return KeychainSecretStore.make(
            configuration: KeychainConfiguration(
                // One Keychain service per server, so a dev account never touches prod's items.
                bundlePrefix: bundleID + (server == .dev && !bundleID.hasSuffix(".dev") ? ".devserver" : ""),
                appGroup: prefix + bundleID, sharedGroup: group
            ),
            process: .app
        )
    }
}
