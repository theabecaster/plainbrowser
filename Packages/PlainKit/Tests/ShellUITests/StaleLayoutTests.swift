#if os(iOS)
import BrowserCore
@_spi(Testing) import DesignSystem
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
@testable import WebEngine

/// Nothing from another moment stays in the layout (owner, 2026-12-17 10:57, b98/b99, the Duo's
/// outer screen: the vertical bar and a bottom pill too wide, running under the bar, until the
/// app left and came back): a resize whose completion never comes still ends, and a layout pass
/// puts back the bar's mode and the chrome's lane from the traits and bounds as they are.
@MainActor
@Suite(.serialized)
struct StaleLayoutTests {
    private static let phoneSize = CGSize(width: 402, height: 874)

    @Test func aResizeWhoseCompletionNeverComesStillEnds() async throws {
        let (browser, window) = try Self.makeHost()
        defer { Self.tearDown(browser, in: window) }
        let coordinator = SilentCoordinator(duration: 0.1)
        browser.windowWillResize(to: Self.phoneSize, with: coordinator)
        #expect(browser.duo.isResizing, "the resize holds the insets while it runs")
        #expect(coordinator.scheduled, "the alongside animation was asked for")
        let missed = Motion.ensuredMissed
        try await eventually { !browser.duo.isResizing }
        #expect(!browser.duo.isResizing, "a resize UIKit never completes ends by itself at its end and a margin")
        #expect(Motion.ensuredMissed > missed, "ended by its deadline, not by a completion")
    }

    @Test func aResizeThatCompletesEndsAtItsCompletion() throws {
        let (browser, window) = try Self.makeHost()
        defer { Self.tearDown(browser, in: window) }
        let coordinator = SilentCoordinator(duration: 0.1)
        browser.windowWillResize(to: Self.phoneSize, with: coordinator)
        coordinator.complete()
        #expect(!browser.duo.isResizing, "the completion ends it")
    }

    @Test func anEarlierResizesDeadlineLeavesTheNextOneAlone() async throws {
        let (browser, window) = try Self.makeHost()
        defer { Self.tearDown(browser, in: window) }
        let missed = Motion.ensuredMissed
        // The first never completes; the second starts before the first's deadline.
        browser.windowWillResize(to: Self.phoneSize, with: SilentCoordinator(duration: 0.1))
        let second = SilentCoordinator(duration: 60)
        browser.windowWillResize(to: Self.phoneSize, with: second)
        try await eventually { Motion.ensuredMissed > missed }
        #expect(Motion.ensuredMissed > missed, "the first resize's deadline ran")
        #expect(browser.duo.isResizing, "and left the running resize alone")
        second.complete()
        #expect(!browser.duo.isResizing)
    }

    @Test func aLayoutPassPutsTheBarsModeBack() throws {
        let (browser, window) = try Self.makeHost()
        defer { Self.tearDown(browser, in: window) }
        #expect(!browser.usesVerticalBar, "no vertical bar here")
        #expect(browser.buttonBar.superview != nil)
        // The glass bar gone as for the vertical bar, while the traits still want it.
        browser.buttonBar.removeFromSuperview()
        #expect(browser.barModeIsStale)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(!browser.barModeIsStale, "the pass applied the mode the traits ask for")
        #expect(browser.buttonBar.superview != nil, "one bar: the glass bar is back")
    }

    @Test func aLayoutPassPutsTheLaneBack() throws {
        let (browser, window) = try Self.makeHost()
        defer { Self.tearDown(browser, in: window) }
        let lane = try #require(browser.duo.layout?.chromeLane)
        // A lane from another moment (the bar's column on the other side).
        browser.duo.laneLeading.constant = lane.lowerBound + 80
        browser.duo.laneWidth.constant = lane.upperBound - lane.lowerBound + 40
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.duo.laneLeading.constant == lane.lowerBound)
        #expect(browser.duo.laneWidth.constant == lane.upperBound - lane.lowerBound)
        #expect(browser.pill.frame.maxX <= window.bounds.width - browser.view.safeAreaInsets.right + 0.5,
                "the pill ends inside the page's width")
    }

    @Test func aReturnLaysTheWindowOutAgain() throws {
        let (browser, window) = try Self.makeHost()
        defer { Self.tearDown(browser, in: window) }
        let lane = try #require(browser.duo.layout?.chromeLane)
        browser.buttonBar.removeFromSuperview()
        browser.duo.laneLeading.constant = lane.lowerBound + 80
        browser.relayOutOnReturn()
        #expect(!browser.barModeIsStale)
        #expect(browser.duo.laneLeading.constant == lane.lowerBound)
    }

    /// Waits for `condition`, polling; the deadline only guards against a hang.
    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline {
            // A poll's interval inside a bounded wait (the deadline's work runs on the main queue).
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Host

    private static func makeHost() throws -> (browser: BrowserViewController, window: UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        let window = UIWindow(frame: CGRect(origin: .zero, size: phoneSize))
        window.traitOverrides.horizontalSizeClass = .compact
        window.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        browser.sheetUI.driver.stop()
        browser.tabsUI.toast.hide(animated: false)
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// A transition coordinator that schedules the alongside work and calls the completion only when
/// told to, or never: the transition UIKit never completes.
@MainActor
private final class SilentCoordinator: NSObject, UIViewControllerTransitionCoordinator {
    private let duration: TimeInterval
    private var completions: [(any UIViewControllerTransitionCoordinatorContext) -> Void] = []
    private(set) var scheduled = false

    init(duration: TimeInterval) { self.duration = duration }

    func complete() {
        let pending = completions
        completions = []
        pending.forEach { $0(self) }
    }

    func animate(
        alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
    ) -> Bool {
        scheduled = true
        animation?(self)
        if let completion { completions.append(completion) }
        return true
    }

    func animateAlongsideTransition(
        in view: UIView?,
        animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
    ) -> Bool {
        animate(alongsideTransition: animation, completion: completion)
    }

    func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}

    var isAnimated: Bool { true }
    var presentationStyle: UIModalPresentationStyle { .none }
    var initiallyInteractive: Bool { false }
    var isInterruptible: Bool { false }
    var isInteractive: Bool { false }
    var isCancelled: Bool { false }
    var transitionDuration: TimeInterval { duration }
    var percentComplete: CGFloat { 0 }
    var completionVelocity: CGFloat { 1 }
    var completionCurve: UIView.AnimationCurve { .easeInOut }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    var containerView: UIView { UIView() }
    var targetTransform: CGAffineTransform { .identity }
}
#endif
