import BrowserCore
@testable import FeatureUI
import Foundation
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
import WebEngine
import XCTest

/// A late frame (a main-thread stall) must never make the side pane's slide catch up by the wall
/// clock (seen on the Duo's inner screen under load: the pane held at 946, then jumped to 836).
/// The slide shows every part of itself without jumping or stepping backward.
/// The page's edge and the bar stay joined to the pane on every frame, the stalled one too (one clock for all three).
/// Hosted in the app because the slide's `SpringDriver` needs a window scene to get frames.
@MainActor
final class SidePaneSlideTests: XCTestCase {
    override func setUp() async throws {
        guard TestIsolation.isActive else {
            XCTFail("the host app is not isolated; Smoke.xctestplan must pass -PlainInMemoryStore")
            throw XCTSkip("not isolated")
        }
    }

    func testOpenSlideNeverJumpsAfterALateFrame() async throws {
        let browser = try Self.makeBrowser()
        let window = try Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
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
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        await waitFrames(5)
        XCTAssertFalse(browser.sidePaneUI.isRequested)
        let probe = await runSlide(browser) {
            _ = browser.openSidePane(.history, cause: .user)
        }
        XCTAssertTrue(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)
        Self.check(probe.samples, opening: true, name: "open")
        Self.checkJoined(probe.frames, name: "open")
    }

    func testCloseSlideNeverJumpsAfterALateFrame() async throws {
        let browser = try Self.makeBrowser()
        let window = try Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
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
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: true, section: .history, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        let paneView = try XCTUnwrap(browser.sidePaneUI.controller?.view)
        guard !paneView.isHidden else {
            XCTFail("expected side pane view to be visible")
            throw XCTSkip("side pane view is hidden")
        }

        let probe = await runSlide(browser) {
            _ = browser.closeSidePane(animated: true, cause: .user)
        }
        XCTAssertFalse(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)
        Self.check(probe.samples, opening: false, name: "close")
        Self.checkJoined(probe.frames, name: "close")
    }

    // MARK: Probe & checks

    private struct Frame {
        let pane: CGFloat
        let pageEnd: CGFloat
        let laneEnd: CGFloat
        let windowEnd: CGFloat
    }

    /// Records the side pane's leading x, the page's trailing edge, and the bar's lane end on
    /// each display frame and stalls the main thread once mid-slide to simulate a late frame.
    @MainActor
    private final class PaneProbe: NSObject {
        private let browser: BrowserViewController
        private var link: CADisplayLink?
        private var movingTicks = 0
        private var stalled = false
        private(set) var frames: [Frame] = []
        var samples: [CGFloat] { frames.map(\.pane) }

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
            let layer = browser.panes.view.layer
            let shown = layer.presentation() ?? layer
            let root = browser.view.layer.presentation() ?? browser.view.layer
            let pageEnd = shown.convert(shown.bounds, to: root).maxX
            let laneEnd = browser.duo.chromeLane.layoutFrame.maxX
            let windowEnd = browser.view.bounds.maxX
            frames.append(Frame(pane: x, pageEnd: pageEnd, laneEnd: laneEnd, windowEnd: windowEnd))
            if let first = frames.first?.pane, abs(x - first) > 0.5 {
                movingTicks += 1
                if movingTicks == 2, !stalled {
                    stalled = true
                    let end = CACurrentMediaTime() + 0.15
                    while CACurrentMediaTime() < end {}
                }
            }
        }
    }

    @MainActor
    private final class FrameCounter: NSObject {
        private(set) var ticks = 0

        @objc func tick(_ link: CADisplayLink) {
            ticks += 1
        }
    }

    private func waitFrames(_ count: Int) async {
        let counter = FrameCounter()
        let link = CADisplayLink(target: counter, selector: #selector(FrameCounter.tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let deadline = CACurrentMediaTime() + 2.0
        while counter.ticks < count, CACurrentMediaTime() < deadline {
            await Task.yield()
        }
    }

    private func runSlide(_ browser: BrowserViewController, action: @MainActor () -> Void) async -> PaneProbe {
        let probe = PaneProbe(browser: browser)
        probe.start()
        defer { probe.stop() }
        action()

        let deadline = CACurrentMediaTime() + 4.0
        var settledCount: Int?
        while CACurrentMediaTime() < deadline {
            if !browser.sidePaneUI.isAnimating {
                if let settled = settledCount {
                    if probe.frames.count >= settled + 3 {
                        break
                    }
                } else {
                    settledCount = probe.frames.count
                }
            } else {
                settledCount = nil
            }
            await Task.yield()
        }
        return probe
    }

    private static func check(_ samples: [CGFloat], opening: Bool, name: String) {
        XCTAssertGreaterThanOrEqual(samples.count, 8, "\(name): frames sampled (\(samples.count))")
        guard samples.count >= 2, let first = samples.first, let last = samples.last else { return }

        let travel = abs(first - last)
        XCTAssertGreaterThan(travel, 100, "\(name): travel (\(travel)) from \(first) to \(last)")

        for index in 1..<samples.count {
            let a = samples[index - 1]
            let b = samples[index]
            let step = opening ? a - b : b - a
            XCTAssertGreaterThanOrEqual(
                step,
                -0.5,
                "\(name): frame \(index) never steps backward (a=\(a), b=\(b), step=\(step), travel=\(travel))"
            )
            XCTAssertLessThanOrEqual(
                step,
                0.3 * travel,
                "\(name): frame \(index) no frame covers more than 30% of the travel (a=\(a), b=\(b), step=\(step), travel=\(travel))"
            )
        }
    }

    private static func checkJoined(_ frames: [Frame], name: String) {
        for (index, frame) in frames.enumerated() {
            let gap = min(frame.pane, frame.windowEnd) - frame.pageEnd
            XCTAssertLessThanOrEqual(
                gap,
                0.5,
                "\(name): frame \(index) page edge stays joined to pane (pane=\(frame.pane), windowEnd=\(frame.windowEnd), pageEnd=\(frame.pageEnd), gap=\(gap))"
            )
            XCTAssertLessThanOrEqual(
                frame.laneEnd,
                min(frame.pane, frame.windowEnd) + 0.5,
                "\(name): frame \(index) bar lane never runs over pane (laneEnd=\(frame.laneEnd), pane=\(frame.pane), windowEnd=\(frame.windowEnd))"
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

    private static func makeWindow(frame: CGRect) throws -> BrowserWindow {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "expected a connected UIWindowScene"
        )
        let window = BrowserWindow(windowScene: scene)
        window.frame = frame
        window.windowLevel = .normal + 1
        return window
    }
}
