import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
@testable import Plain
@testable import ShellUI
@testable import Storage
import UIKit
@testable import WebEngine
import XCTest

/// A slide that turns around, or starts from Full Width, goes on from what is drawn.
/// The content-mode check hears an open once its page has its width.
@MainActor
final class SidePaneSlideTurnTests: XCTestCase {
    override func setUp() async throws {
        guard TestIsolation.isActive else {
            XCTFail("the host app is not isolated; Smoke.xctestplan must pass -PlainInMemoryStore")
            throw XCTSkip("not isolated")
        }
    }

    func testTheContentModeHearsTheOpenAtItsRest() async throws {
        let (browser, window) = try makeHostedBrowser()
        defer { Self.cleanUp(browser, window: window) }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        XCTAssertFalse(browser.sidePaneUI.isRequested)

        let start = ContinuousClock.now
        _ = browser.openSidePane(.history, cause: .user)

        let waitDeadline = CACurrentMediaTime() + 4.0
        var settledAt: ContinuousClock.Instant?
        while CACurrentMediaTime() < waitDeadline {
            if !browser.sidePaneUI.isAnimating {
                settledAt = ContinuousClock.now
                break
            }
            await Task.yield()
        }

        let rest = try XCTUnwrap(settledAt, "expected the open slide to finish within 4 s")
        XCTAssertTrue(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)

        let deadline = try XCTUnwrap(
            browser.session.pool.modeChecks.pendingDeadline,
            "a desktop/mobile check is pending after the open's rest"
        )
        let settleDelay = browser.session.pool.modeChecks.settleDelay
        XCTAssertGreaterThanOrEqual(
            deadline,
            start + settleDelay + .milliseconds(250),
            "the check is scheduled after the slide, not at its start: no 0.35 s slide is over in under 250 ms (delta=\(start.duration(to: deadline)), settleDelay=\(settleDelay))"
        )
        XCTAssertGreaterThanOrEqual(
            deadline,
            rest + settleDelay - .milliseconds(120),
            "the check is scheduled from the rest, when the page has its new width, not from the start while it was held wide (delta=\(rest.duration(to: deadline)), settleDelay=\(settleDelay))"
        )
    }

    func testACloseFromFullWidthKeepsTheBarWhereItIs() async throws {
        let (browser, window) = try makeHostedBrowser()
        defer { Self.cleanUp(browser, window: window) }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        browser.setSidePane(open: true, section: .history, takesOver: true, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        XCTAssertTrue(browser.sidePaneUI.takesOver)

        let start = browser.duo.chromeLane.layoutFrame.maxX
        let probe = await runSlide(browser) {
            _ = browser.closeSidePane(animated: true, cause: .user)
        }
        let frames = probe.frames
        Self.dump(frames, name: "close-full-width")

        XCTAssertFalse(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)
        XCTAssertGreaterThanOrEqual(
            frames.count,
            5,
            "close from Full Width: expected at least 5 frames, got \(frames.count)"
        )
        for (index, frame) in frames.enumerated() {
            XCTAssertEqual(
                frame.laneEnd,
                start,
                accuracy: 0.5,
                "close from Full Width: frame \(index) keeps bar lane end where it is because closing from Full Width changes nothing for the bar (laneEnd=\(frame.laneEnd), start=\(start))"
            )
        }
    }

    func testAReopenMidCloseGoesOnFromWhereThePaneIs() async throws {
        let (browser, window) = try makeHostedBrowser()
        defer { Self.cleanUp(browser, window: window) }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        browser.setSidePane(open: true, section: .history, takesOver: true, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        XCTAssertTrue(browser.sidePaneUI.takesOver)

        let probe = PaneProbe(browser: browser)
        probe.start()
        defer { probe.stop() }

        _ = browser.closeSidePane(animated: true, cause: .user)
        let turnDeadline = CACurrentMediaTime() + 4.0
        while probe.frames.count < 3, browser.sidePaneUI.isAnimating, CACurrentMediaTime() < turnDeadline {
            await Task.yield()
        }

        _ = browser.openSidePane(.history, cause: .user)
        await waitForSlideEnd(browser, probe: probe)

        let frames = probe.frames
        Self.dump(frames, name: "reopen-mid-close")

        XCTAssertTrue(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)
        XCTAssertGreaterThanOrEqual(
            frames.count,
            8,
            "reopen mid-close: expected at least 8 frames, got \(frames.count)"
        )

        let maxStep = 0.15 * browser.view.bounds.width
        for index in 1..<frames.count {
            let a = frames[index - 1].pane
            let b = frames[index].pane
            let step = abs(b - a)
            XCTAssertLessThanOrEqual(
                step,
                maxStep,
                "reopen mid-close: frame \(index) goes on from where it is drawn without jumping at the turn (a=\(a), b=\(b), step=\(step), limit=\(maxStep))"
            )
        }

        let restingX = try XCTUnwrap(
            browser.duo.layout?.sidePaneColumn?.minX,
            "expected a resting sidePaneColumn in layout"
        )
        let lastPane = try XCTUnwrap(frames.last?.pane, "expected at least one recorded frame")
        XCTAssertEqual(
            lastPane,
            restingX,
            accuracy: 0.5,
            "reopen mid-close: final pane x (\(lastPane)) equals the resting column's x (\(restingX))"
        )
    }

    // MARK: Probe & frame waiting

    private struct Frame {
        let time: CFTimeInterval
        let pane: CGFloat
        let pageEnd: CGFloat
        let laneEnd: CGFloat
        let windowEnd: CGFloat
    }

    /// Records the side pane's leading x, the page's trailing edge, and the bar's lane end on
    /// each drawn frame.
    @MainActor
    private final class PaneProbe: NSObject {
        private let browser: BrowserViewController
        private var link: CADisplayLink?
        private(set) var ticks = 0
        private(set) var frames: [Frame] = []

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
            ticks += 1
            guard let view = browser.sidePaneUI.controller?.view,
                  !view.isHidden,
                  !(view.layer.presentation()?.isHidden ?? true) else { return }
            let x = (view.layer.presentation() ?? view.layer).frame.minX
            let layer = browser.panes.view.layer
            let shown = layer.presentation() ?? layer
            let root = browser.view.layer.presentation() ?? browser.view.layer
            let pageEnd = shown.convert(shown.bounds, to: root).maxX
            let laneEnd = browser.duo.chromeLane.layoutFrame.maxX
            let windowEnd = browser.view.bounds.maxX
            frames.append(
                Frame(
                    time: link.timestamp,
                    pane: x,
                    pageEnd: pageEnd,
                    laneEnd: laneEnd,
                    windowEnd: windowEnd
                )
            )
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
        let deadline = CACurrentMediaTime() + 4.0
        while counter.ticks < count, CACurrentMediaTime() < deadline {
            await Task.yield()
        }
    }

    private func waitForSlideEnd(_ browser: BrowserViewController, probe: PaneProbe) async {
        let deadline = CACurrentMediaTime() + 4.0
        var settledTick: Int?
        while CACurrentMediaTime() < deadline {
            if !browser.sidePaneUI.isAnimating {
                if let settled = settledTick {
                    if probe.ticks >= settled + 3 {
                        break
                    }
                } else {
                    settledTick = probe.ticks
                }
            } else {
                settledTick = nil
            }
            await Task.yield()
        }
    }

    private func runSlide(_ browser: BrowserViewController, action: @MainActor () -> Void) async -> PaneProbe {
        let probe = PaneProbe(browser: browser)
        probe.start()
        defer { probe.stop() }
        action()
        await waitForSlideEnd(browser, probe: probe)
        return probe
    }

    private static func dump(_ frames: [Frame], name: String) {
        guard let firstTime = frames.first?.time else { return }
        for (index, frame) in frames.enumerated() {
            let t = String(format: "%.4f", frame.time - firstTime)
            let pane = String(format: "%.1f", Double(frame.pane))
            let pageEnd = String(format: "%.1f", Double(frame.pageEnd))
            let laneEnd = String(format: "%.1f", Double(frame.laneEnd))
            print("[slide-turn-trace] \(name) \(index) t=\(t) pane=\(pane) pageEnd=\(pageEnd) laneEnd=\(laneEnd)")
        }
    }

    // MARK: Helpers

    private func makeHostedBrowser() throws -> (browser: BrowserViewController, window: BrowserWindow) {
        let browser = try Self.makeBrowser()
        let window = try Self.makeWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        return (browser, window)
    }

    private static func cleanUp(_ browser: BrowserViewController, window: BrowserWindow) {
        browser.sheetUI.driver.jump(to: 0)
        browser.messagesUI.surfaceDriver.jump(to: 0)
        browser.sidePaneUI.divider?.cancel(relayout: false)
        browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
        window.isHidden = true
        window.rootViewController = nil
    }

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
