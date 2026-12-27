#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
@testable import ShellUI
import Storage
@testable import TabGalleryUI
import Testing
import UIKit
import WebEngine

/// The sidebar floating over the page: at rest its shadow has a path (scrolling its list redraws
/// nothing), and a new size never keeps the old shape.
@MainActor @Suite(.serialized) struct SidebarShadowTests {
    @Test func aRestingFloatingSidebarHasAShadowPath() async throws {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        // Nothing comes back from the test app's scene: a side pane another suite left open there leaves
        // the sidebar no room to open.
        browser.sidePaneUI.didRestore = true
        browser.duo.didRestoreSidebar = true
        browser.loadViewIfNeeded()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        window.rootViewController = browser
        window.isHidden = false
        let scene = window.windowScene
        defer {
            window.isHidden = true
            window.rootViewController = nil
            // Opened below, it is kept there for the next window.
            if let scene { SceneState.set("", forKey: "plain.sidebarState", in: scene.session) }
        }
        // An iPad's window, on any simulator.
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        browser.updateTraitsIfNeeded()
        browser.duo.tabLayout = .left
        browser.updateDuoLayout()
        browser.setSidebar(.expanded, flicked: false)
        // A poll on the settle's end, which comes on the main queue; 30 s only guards a hang.
        let deadline = ContinuousClock.now + .seconds(30)
        while browser.duo.sidebarInterval != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let sidebar = try #require(browser.duo.sidebar)
        try #require(sidebar.floats)
        let path = try #require(sidebar.view.layer.shadowPath)
        #expect(path.boundingBox == sidebar.view.bounds)

        sidebar.view.bounds.size.height -= 100
        sidebar.view.layoutIfNeeded()
        #expect(sidebar.view.layer.shadowPath == nil, "the old shape is gone")
        // A rotation or a window resize ends: the path comes back in the new shape.
        let rotation = Rotation()
        sidebar.viewWillTransition(to: sidebar.view.bounds.size, with: rotation)
        #expect(sidebar.view.layer.shadowPath == nil, "nothing before it ends")
        rotation.end()
        #expect(sidebar.view.layer.shadowPath?.boundingBox == sidebar.view.bounds)
    }

    /// A size change the test ends itself.
    private final class Rotation: NSObject, UIViewControllerTransitionCoordinator {
        private var completions: [(any UIViewControllerTransitionCoordinatorContext) -> Void] = []
        func end() { for completion in completions { completion(self) } }

        func animate(
            alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
            completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
        ) -> Bool {
            if let completion { completions.append(completion) }
            return true
        }
        func animateAlongsideTransition(
            in view: UIView?, animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
            completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)? = nil
        ) -> Bool { animate(alongsideTransition: animation, completion: completion) }
        func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
        func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}

        var isAnimated: Bool { true }
        var presentationStyle: UIModalPresentationStyle { .none }
        var initiallyInteractive: Bool { false }
        var isInterruptible: Bool { false }
        var isInteractive: Bool { false }
        var isCancelled: Bool { false }
        var transitionDuration: TimeInterval { 0.3 }
        var percentComplete: CGFloat { 0 }
        var completionVelocity: CGFloat { 1 }
        var completionCurve: UIView.AnimationCurve { .easeInOut }
        var targetTransform: CGAffineTransform { .identity }
        var containerView: UIView { UIView() }
        func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
        func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    }
}
#endif
