import Foundation

/// Whether this launch is an isolated test run, and where such a run keeps its state.
///
/// UI tests, perf runs and captures may run on a phone in daily use, so an isolated run must never
/// read or change its tabs, history, settings, cookies, icon, downloads or clipboard. Every piece
/// of state outside the run goes through this type:
///
/// - the database, tab state, thumbnails, downloads and TipKit's datastore: `directory`, or an
///   in-memory database;
/// - user defaults: `defaults`, a separate suite, never `UserDefaults.standard`;
/// - website data: a separate store of its own (WebEngine, `AppWebsiteData`);
/// - the Home Screen icon, Photos and the general pasteboard: stubbed or a private pasteboard.
///
/// Shared on purpose: WebKit's compiled content-blocking lists
/// (`WKContentRuleListStore.default()`), which hold no user data and would take seconds to
/// recompile on every test launch.
///
/// The arguments work in Release too (the perf gate runs Release). They only ever point the app at
/// throwaway state.
public nonisolated enum TestIsolation {
    /// A fresh, empty database in memory and fresh defaults, every launch.
    public static let inMemoryArgument = "-PlainInMemoryStore"
    /// A database, tab state and defaults in a temporary folder that survive relaunches. Takes
    /// precedence over `inMemoryArgument`.
    public static let testStoreArgument = "-PlainTestStore"
    /// With `testStoreArgument`: empty the temporary store first.
    public static let resetArgument = "-PlainResetStore"
    /// The accessibility identifier of the marker every window carries in an isolated run. The UI
    /// tests stop when it is missing.
    public static let markerIdentifier = "plainTestIsolation"
    /// Added to the marker's value once the database is open, migrated and attached, so a test can
    /// wait for the store.
    public static let storeReadyValue = "store:ready"
    /// The user-defaults suite isolated runs use: one per mode, so an in-memory run (which empties
    /// its suite) never clears what the test store keeps.
    public static var defaultsSuiteName: String { suiteName(for: mode) }

    public static func suiteName(for mode: Mode) -> String {
        "plain.isolated-tests.\(mode.rawValue)"
    }
    /// The private pasteboard isolated runs copy to instead of the general one.
    public static let pasteboardName = "plain.isolated-tests"

    public enum Mode: String, Sendable {
        case off
        case inMemory
        case testStore
    }

    public static func mode(for arguments: [String]) -> Mode {
        if arguments.contains(testStoreArgument) { return .testStore }
        if arguments.contains(inMemoryArgument) { return .inMemory }
        return .off
    }

    public static let mode = mode(for: ProcessInfo.processInfo.arguments)

    public static var isActive: Bool { mode != .off }

    /// `-PlainUITestNoMenuDrag`, isolated runs only: links, strip tabs and sidebar rows can't be
    /// dragged. A long press that opens a menu over something draggable also begins UIKit's drag
    /// lift, paused while the menu is up; XCUITest counts that as an animation and waits 60 s
    /// before each step taken with the menu open (docs/decisions.md, "UI test idle stalls").
    public static let disablesMenuDrag = isActive
        && ProcessInfo.processInfo.arguments.contains("-PlainUITestNoMenuDrag")

    /// Isolated Debug runs: the app's test marker counts each moment a UI test waits on (`note`).
    /// Set by the app; nil otherwise.
    @MainActor public static var noted: ((String) -> Void)?

    /// A moment a UI test waits on happened ("pageLoaded", "postView", "postFrameLoaded",
    /// "postFrameSamePost"). Does nothing where the app set no counter.
    @MainActor public static func note(_ event: String) {
        guard isActive else { return }
        noted?(event)
    }

    /// `-PlainHoldTabSwitch`, isolated Debug runs only: holds the first slide of a Next Tab /
    /// Previous Tab switch at its end until another press queues behind it (or `tabSwitchHoldLimit`
    /// passes), so queued-press tests overlap even on a loaded simulator.
    public static let holdsTabSwitch = isActive
        && ProcessInfo.processInfo.arguments.contains("-PlainHoldTabSwitch")

    /// If a test fails to queue a second press, the held slide still hands over after this.
    public static let tabSwitchHoldLimit: Duration = .seconds(30)

    /// `PostFrame`'s load deadline in isolated runs: a loaded simulator can take longer than
    /// `FixedChoices.postFrameLoadWait` to deliver a local test-site embed.
    public static let postFrameLoadWaitUnderTest: Duration = .seconds(60)

    public static let resetRequested = mode == .testStore
        && ProcessInfo.processInfo.arguments.contains(resetArgument)

    /// The folder for everything an isolated run writes; nil when not isolated. The test store's
    /// folder is fixed so it survives relaunches; an in-memory run gets a new one per launch.
    public static let directory: URL? = {
        let temporary = FileManager.default.temporaryDirectory
        switch mode {
        case .off: return nil
        case .testStore: return temporary.appending(path: "PlainUITestStore", directoryHint: .isDirectory)
        case .inMemory: return temporary.appending(path: "Plain-\(UUID().uuidString)", directoryHint: .isDirectory)
        }
    }()

    public static func folder(_ name: String) -> URL? {
        directory?.appending(path: name, directoryHint: .isDirectory)
    }

    /// The user defaults for every key the app owns: `.standard` normally, a separate suite in an
    /// isolated run, emptied at the start of an in-memory run or a test-store reset.
    /// `nonisolated(unsafe)`: `UserDefaults` is documented thread-safe but not marked `Sendable`.
    nonisolated(unsafe) public static let defaults: UserDefaults = {
        guard mode != .off else { return .standard }
        let name = defaultsSuiteName
        // Fails closed: an isolated run never falls back to the user's defaults.
        guard let suite = UserDefaults(suiteName: name) else {
            fatalError("isolated test run without its defaults suite \(name)")
        }
        if mode == .inMemory || resetRequested {
            suite.removePersistentDomain(forName: name)
        }
        return suite
    }()
}
