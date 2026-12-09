import Foundation

/// The guard on a test build that sits on real data (docs/research/passwords-probe.md, "The
/// guard").
///
/// The password probe is a Debug build under the production bundle id, signed for development.
/// Installed over the TestFlight app it has the owner's real container in front of it: his
/// databases, his App Group, his Keychain groups, his iCloud sync state. A development-signed
/// build talks to CloudKit's Development environment and the development push environment, and
/// may be older or newer than the build that wrote those stores. So such a build does one
/// thing only: the probe, in an in-memory launch that test isolation keeps away from all of it.
/// Opened any other way (its icon, a link, a notification, a background launch) it shows one
/// screen and touches nothing.
///
/// The decision is here, pure, so every combination is tested; the app asks it before anything
/// else runs (`Plain/main.swift`), and the extensions ask `extensionIsInert`.
public enum TestBuildGuard {
    public enum Launch: Sendable, Equatable {
        /// Not a guarded build: Release (TestFlight, the App Store), Plain Dev, a simulator.
        case normal
        /// A guarded build, launched for the probe with an in-memory store: the app runs, isolated.
        case probe
        /// A guarded build opened any other way: one screen, nothing else.
        case stopped
    }

    /// For the simulator's UI test of the stopped screen: `PLAIN_TEST_BUILD_GUARD=1` in the
    /// environment makes a Debug build guarded whatever its bundle id and wherever it runs. It
    /// can only add the guard, never take it away.
    public static let environmentOverride = "PLAIN_TEST_BUILD_GUARD"

    /// What the stopped screen says.
    public static let stoppedTitle = "Test build"
    public static let stoppedText = "Open it from the Mac."
    public static let stoppedIdentifier = "testBuild.stopped"

    public static func launch(
        isDebug: Bool, isSimulator: Bool, bundleID: String?, arguments: [String], environment: [String: String]
    ) -> Launch {
        guard isGuarded(isDebug: isDebug, isSimulator: isSimulator, appBundleID: bundleID, environment: environment) else {
            return .normal
        }
        // Both, and the in-memory store really in effect (`-PlainTestStore` would win over it
        // and keep files across launches).
        guard arguments.contains(PasswordSaveProbe.argument), TestIsolation.mode(for: arguments) == .inMemory else {
            return .stopped
        }
        return .probe
    }

    /// Whether an extension of the app must do nothing: it is embedded in a guarded build.
    /// Extensions get no launch arguments, so there is no probe mode for them. `bundleID` is the
    /// extension's own (`<app id>.share`); Plain Dev's (`<app id>.dev.share`) is not guarded.
    public static func extensionIsInert(isDebug: Bool, isSimulator: Bool, bundleID: String?, environment: [String: String]) -> Bool {
        let app = bundleID.flatMap { id in id.lastIndex(of: ".").map { String(id[..<$0]) } }
        return isGuarded(isDebug: isDebug, isSimulator: isSimulator, appBundleID: app, environment: environment)
    }

    /// A Debug build with the production bundle id on a device: only ever the probe build (or a
    /// build run straight from Xcode with no suffix, which is the same danger).
    private static func isGuarded(isDebug: Bool, isSimulator: Bool, appBundleID: String?, environment: [String: String]) -> Bool {
        guard isDebug else { return false }
        if environment[environmentOverride] == "1" { return true }
        return !isSimulator && appBundleID == WebBrowserEntitlement.grantedBundleID
    }

    // MARK: This process

    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    private static var isSimulatorBuild: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    /// This launch of the app.
    public static let current = launch(
        isDebug: isDebugBuild, isSimulator: isSimulatorBuild, bundleID: Bundle.main.bundleIdentifier,
        arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment
    )

    /// This process, when it is an extension.
    public static let currentExtensionIsInert = extensionIsInert(
        isDebug: isDebugBuild, isSimulator: isSimulatorBuild, bundleID: Bundle.main.bundleIdentifier,
        environment: ProcessInfo.processInfo.environment
    )

    /// The backstop, at each door to real data (the database, the stores, Messages, iCloud sync,
    /// the App Group's inbox): a stopped launch that reaches one ends there. A crash touches
    /// nothing; going on might.
    public static func requireNotStopped(_ what: StaticString = #function) {
        if current == .stopped { fatalError("test build guard: \(what) reached in a stopped launch") }
    }
}
