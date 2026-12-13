#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import ShellUI
@testable import Storage
import Testing
import UIKit
import WebEngine

/// A late frame (a main-thread stall) must never make the side pane's slide catch up by the wall
/// clock (seen on the Duo's inner screen under load: the pane held at 946, then jumped to 836).
/// The slide shows every part of itself without jumping or stepping backward.
@Suite(.serialized) @MainActor struct SidePaneSlideTests {
    @Test func openSlideNeverJumpsAfterALateFrame() async throws {
        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.sheetUI.driver.jump(to: 0)
            browser.messagesUI.surfaceDriver.jump(to: 0)
            browser.sidePaneUI.divider?.cancel(relayout: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.duo.layout?.sidePaneAvailable == true)

        #expect(!browser.sidePaneUI.isRequested)
        let samples = await runSlide(browser) {
            _ = browser.openSidePane(.history, cause: .user)
        }
        #expect(browser.sidePaneUI.isRequested)
        #expect(!browser.sidePaneUI.isAnimating)
        Self.check(samples, opening: true, name: "open")
    }

    @Test func closeSlideNeverJumpsAfterALateFrame() async throws {
        let browser = try Self.makeBrowser()
        let window = Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        defer {
            browser.sheetUI.driver.jump(to: 0)
            browser.messagesUI.surfaceDriver.jump(to: 0)
            browser.sidePaneUI.divider?.cancel(relayout: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        #expect(browser.duo.layout?.sidePaneAvailable == true)

        _ = browser.openSidePane(.history, cause: .user)
        browser.settleSidePane()
        browser.view.layoutIfNeeded()
        let paneView = try #require(browser.sidePaneUI.controller?.view)
        try #require(!paneView.isHidden)

        let samples = await runSlide(browser) {
            _ = browser.closeSidePane(animated: true, cause: .user)
        }
        #expect(!browser.sidePaneUI.isRequested)
        #expect(!browser.sidePaneUI.isAnimating)
        Self.check(samples, opening: false, name: "close")
    }

    // MARK: Probe & checks

    /// Records the side pane's leading x on each display frame and stalls the main thread once
    /// mid-slide to simulate a late frame.
    @MainActor
    private final class PaneProbe: NSObject {
        private let browser: BrowserViewController
        private var link: CADisplayLink?
        private var movingTicks = 0
        private var stalled = false
        private(set) var samples: [CGFloat] = []

        init(browser: BrowserViewController) {
            self.browser = browser
        }

        func start() {
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let view = browser.sidePaneUI.controller?.view, !view.isHidden else { return }
            let x = (view.layer.presentation() ?? view.layer).frame.minX
            samples.append(x)
            if let first = samples.first, abs(x - first) > 0.5 {
                movingTicks += 1
                if movingTicks == 2, !stalled {
                    stalled = true
                    let end = CACurrentMediaTime() + 0.15
                    while CACurrentMediaTime() < end {}
                }
            }
        }
    }

    private func runSlide(_ browser: BrowserViewController, action: @MainActor () -> Void) async -> [CGFloat] {
        let probe = PaneProbe(browser: browser)
        probe.start()
        defer { probe.stop() }
        action()

        let deadline = CACurrentMediaTime() + 4.0
        var settledCount: Int?
        while CACurrentMediaTime() < deadline {
            if !browser.sidePaneUI.isAnimating {
                if let settled = settledCount {
                    if probe.samples.count >= settled + 3 {
                        break
                    }
                } else {
                    settledCount = probe.samples.count
                }
            } else {
                settledCount = nil
            }
            await Task.yield()
        }
        return probe.samples
    }

    private static func check(_ samples: [CGFloat], opening: Bool, name: String) {
        #expect(samples.count >= 8, "\(name): frames sampled (\(samples.count))")
        guard samples.count >= 2, let first = samples.first, let last = samples.last else { return }

        let travel = abs(first - last)
        #expect(travel > 100, "\(name): travel (\(travel)) from \(first) to \(last)")

        for index in 1..<samples.count {
            let a = samples[index - 1]
            let b = samples[index]
            let step = opening ? a - b : b - a
            #expect(
                step >= -0.5,
                "\(name): frame \(index) never steps backward (a=\(a), b=\(b), step=\(step), travel=\(travel))"
            )
            #expect(
                step <= 0.3 * travel,
                "\(name): frame \(index) no frame covers more than 30% of the travel (a=\(a), b=\(b), step=\(step), travel=\(travel))"
            )
        }
    }

    // MARK: Helpers

    private static func makeUnloadedBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        return BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
    }

    private static func makeBrowser() throws -> BrowserViewController {
        let browser = try makeUnloadedBrowser()
        browser.loadViewIfNeeded()
        return browser
    }

    private static func makeWindow(frame: CGRect) -> BrowserWindow {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = BrowserWindow(windowScene: scene)
            window.frame = frame
            return window
        }
        return BrowserWindow(frame: frame)
    }
}
#endif
