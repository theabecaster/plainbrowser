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
        browser.loadViewIfNeeded()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        window.rootViewController = browser
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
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
        sidebar.restShadow()
        #expect(sidebar.view.layer.shadowPath?.boundingBox == sidebar.view.bounds)
    }
}
#endif
