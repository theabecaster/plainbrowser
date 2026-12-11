#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import FeatureUI

/// The Passport's screens keep their state when the window's width class becomes known or
/// changes (747382be3, found on the iPad mini in matrix-r): the scanner's presentation once
/// branched around the Passport on the width, so the first report rebuilt everything under it,
/// and the new phone's code sheet, owned by the sign-in screen, came up again with a new code
/// while the key was coming in. Here the window's width class is forced from unknown to regular
/// and back, whatever a simulator's row would report, and the screen under the Passport's own
/// wiring (`ScannerByWindowWidth`) must be the same one throughout. The UI test
/// testAWidthChangeKeepsTheKeyComingIn is the second guard, on a device row.
@MainActor
@Suite(.serialized) struct ScannerPresentationWidthTests {
    /// What the screen under the wiring went through.
    @MainActor final class Log {
        /// Each identity the screen had: a rebuilt screen starts with a new one.
        var identities: [UUID] = []
        /// Each width class the reader reported.
        var reports: [Bool?] = []
    }

    /// Stands for the sign-in screen: its state (here an identity, there the code sheet it shows)
    /// lives as long as the screen does.
    private struct Screen: View {
        let log: Log
        @State private var identity = UUID()
        var body: some View {
            Color.clear.onAppear { log.identities.append(identity) }
        }
    }

    private struct Host: View {
        let coordinator: PassportCoordinator
        let log: Log
        @State private var windowIsRegular: Bool?
        var body: some View {
            Screen(log: log)
                .modifier(ScannerByWindowWidth(coordinator: coordinator, windowIsRegular: $windowIsRegular))
                .onChange(of: windowIsRegular) { _, now in log.reports.append(now) }
        }
    }

    /// Turns the main run loop (SwiftUI's updates, the reader's task) until `done`, for at most
    /// ten seconds: it waits for the event, never a fixed time.
    private func settle(_ window: UIWindow, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !done(), Date() < deadline {
            window.layoutIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            await Task.yield()
        }
    }

    @Test func aWidthClassBecomingKnownOrChangingKeepsTheScreenUnderTheScanner() async throws {
        let coordinator = PassportCoordinator(service: PassportFixtureService.signedIn(), authorizer: ScriptedAuthorizer(), environment: .dev)
        let log = Log()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 744, height: 1133))
        // An iPad's window: regular from its first report, where the screen first drew compact
        // (unknown).
        window.traitOverrides.horizontalSizeClass = .regular
        let host = UIHostingController(rootView: Host(coordinator: coordinator, log: log))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        await settle(window) { log.reports.contains(true) }
        try #require(log.reports.contains(true), "the reader never reported the regular width: \(log.reports)")
        #expect(Set(log.identities).count == 1, "the screen was rebuilt when the width became known: \(log.identities.count) identities")
        // A window resized to compact (Split View), then back.
        window.traitOverrides.horizontalSizeClass = .compact
        await settle(window) { log.reports.last == false }
        window.traitOverrides.horizontalSizeClass = .regular
        await settle(window) { log.reports.last == true && log.reports.count >= 3 }
        #expect(log.reports.count >= 3, "the reader missed a change: \(log.reports)")
        #expect(Set(log.identities).count == 1, "the screen was rebuilt when the width changed: \(log.identities.count) identities")
    }
}
#endif
