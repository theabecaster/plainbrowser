#if canImport(UIKit)
import DesignSystem
import UIKit
import XCTest
@testable import TabGalleryUI

/// The plate's fade from the tab left to the tab chosen is a layer animation at its own pace, in
/// the tab row and in the sidebar: started as a UIKit animation inside the list's update it could
/// stay open for good (docs/decisions.md, "UI test idle stalls").
@MainActor
final class FocusFadeTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    private func show(_ list: UIViewController, frame: CGRect) throws {
        let host = try XCTUnwrap(window.rootViewController)
        host.addChild(list)
        host.view.addSubview(list.view)
        list.didMove(toParent: host)
        list.view.frame = frame
        list.view.layoutIfNeeded()
    }

    /// The outline's fades on any layer under `view`.
    private func fades(under view: UIView) -> [CASpringAnimation] {
        var found: [CASpringAnimation] = []
        func walk(_ layer: CALayer) {
            if let fade = layer.animation(forKey: "plain.fade.borderWidth") as? CASpringAnimation { found.append(fade) }
            layer.sublayers?.forEach(walk)
        }
        walk(view.layer)
        return found
    }

    private func checkFade(in view: UIView, change: () -> Void) async throws {
        try XCTSkipIf(Motion.prefersCrossfade, "Reduce Motion shows the change at once")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(fades(under: view).isEmpty, "nothing fades at rest")
        change()
        let started = fades(under: view)
        XCTAssertEqual(started.count, 2, "the tab left and the tab chosen both fade")
        let own = CASpringAnimation(perceptualDuration: Motion.quickSpring.duration, bounce: Motion.quickSpring.bounce)
        for fade in started {
            XCTAssertEqual(fade.duration, own.settlingDuration, accuracy: 0.001, "its own pace, not the list update's")
            XCTAssertEqual(fade.stiffness, own.stiffness, accuracy: 0.01)
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(fades(under: view).isEmpty, "the fade ends")
    }

    func testTheRowsPlateFadesOnItsLayer() async throws {
        let data = FakeSideTabs(count: 3, cached: true)
        let strip = TabStripViewController(dataSource: data)
        try show(strip, frame: CGRect(x: 0, y: 80, width: 951, height: 34))
        try await checkFade(in: strip.view) {
            data.focusedTabID = data.regularTabs[1].id
            strip.reloadTabs()
        }
    }

    func testTheSidebarsMarkFadesOnItsLayer() async throws {
        let data = FakeSideTabs(count: 3, cached: true)
        let sidebar = SideTabsViewController(dataSource: data)
        try show(sidebar, frame: CGRect(x: 0, y: 0, width: 300, height: 669))
        try await checkFade(in: sidebar.view) {
            data.focusedTabID = data.regularTabs[1].id
            sidebar.reloadTabs()
        }
    }
}
#endif
