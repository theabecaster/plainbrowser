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

    /// An animated open pauses content-mode checks (`panesWillChange`) when it starts holding the
    /// page; that pause must always be owed its end notice, whether or not the page's size changes
    /// later.
    func testAnOpensHoldOnThePageIsAlwaysOwedItsEnd() async throws {
        let (browser, window) = try makeHostedBrowser()
        defer { Self.cleanUp(browser, window: window) }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: false, takesOver: false, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        XCTAssertFalse(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.session.pool.modeChecks.panesChanging)

        browser.setSidePane(open: true, section: .history, takesOver: false, flicked: false, animated: true, cause: .user)
        XCTAssertTrue(
            browser.session.pool.modeChecks.panesChanging,
            "precondition: the open's hold paused the checks"
        )
        XCTAssertTrue(
            browser.sidePaneUI.slideOwesPanesDidChange,
            "a paused check is owed its end notice from the moment the hold starts"
        )

        let waitDeadline = CACurrentMediaTime() + 4.0
        while browser.sidePaneUI.isAnimating, CACurrentMediaTime() < waitDeadline {
            await Task.yield()
        }
        await waitFrames(3)

        XCTAssertTrue(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating, "expected the open slide to finish within 4 s")
        XCTAssertFalse(
            browser.session.pool.modeChecks.panesChanging,
            "the open's hold on the page ended at its rest"
        )
        XCTAssertFalse(browser.sidePaneUI.slideOwesPanesDidChange)
    }

    func testAReopenFromFullWidthNearItsRestKeepsTheBarInTheWindow() async throws {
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

        let recorder = LaneRecorder(browser: browser)
        let probe = PaneProbe(browser: browser) { [weak recorder] in
            recorder?.record(source: "probe")
        }
        probe.start()
        defer { probe.stop() }

        #if DEBUG
        SpringDriver.debugOnTick = { [weak recorder, weak browser] driver, tick in
            guard let recorder, let browser, driver === browser.sidePaneUI.slideDriver else { return }
            if recorder.isRecording {
                recorder.reopenDriverTicks += 1
                recorder.record(source: "driver")
            } else if !tick.first {
                recorder.closeTicks += 1
            }
        }
        defer { SpringDriver.debugOnTick = nil }
        #endif

        _ = browser.closeSidePane(animated: true, cause: .user)
        let restColumn = try XCTUnwrap(
            browser.sidePaneColumnIfOpened(),
            "expected a resting side pane column when reopening from Full Width"
        )
        let restX = restColumn.minX
        XCTAssertGreaterThan(restX, 0, "precondition: side pane column rests inside the window")

        let turnDeadline = CACurrentMediaTime() + 4.0
        var turnDrawnX: CGFloat = 0
        while browser.sidePaneUI.isAnimating, CACurrentMediaTime() < turnDeadline {
            let leading = browser.sidePaneUI.leading?.constant ?? 0
            let tx = browser.sidePaneUI.controller?.view.transform.tx ?? 0
            let drawnX = leading + browser.sidePaneDirection * tx
            turnDrawnX = drawnX
            if drawnX >= restX {
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(
            browser.sidePaneUI.isAnimating,
            "precondition: close from Full Width is still in flight when passing the side pane's resting column (drawnX=\(turnDrawnX), restX=\(restX))"
        )

        recorder.isRecording = true
        recorder.record(source: "reopen")
        _ = browser.openSidePane(.history, cause: .user)
        await waitForSlideEnd(browser, probe: probe)
        recorder.record(source: "rest")

        let samples = recorder.samples
        Self.dumpLane(samples, name: "reopen-full-width-near-rest", drawnX: turnDrawnX, restX: restX)

        XCTAssertTrue(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating, "expected the reopen slide to finish within 4 s")
        #if DEBUG
        XCTAssertGreaterThan(recorder.closeTicks, 0, "expected the close slide driver to tick before reopening")
        XCTAssertGreaterThan(recorder.reopenDriverTicks, 0, "expected the reopen slide driver to tick")
        #endif
        XCTAssertGreaterThanOrEqual(
            samples.count,
            5,
            "reopen from Full Width near rest: expected at least 5 lane samples, got \(samples.count)"
        )

        let windowWidth = window.bounds.width
        let maxWidthJump = 0.25 * windowWidth
        for (index, sample) in samples.enumerated() {
            let leading = sample.laneLeading
            let width = sample.laneWidth
            XCTAssertTrue(
                width.isFinite && width >= 0 && width <= windowWidth,
                "the bar's lane stays in the window (sample \(index) [\(sample.source)]: laneLeading=\(leading), laneWidth=\(width), windowWidth=\(windowWidth))"
            )
            XCTAssertTrue(
                leading.isFinite && leading >= -1 && leading <= windowWidth + 1,
                "the bar's lane stays in the window (sample \(index) [\(sample.source)]: laneLeading=\(leading), laneWidth=\(width), windowWidth=\(windowWidth))"
            )
            if index > 0 {
                let previous = samples[index - 1].laneWidth
                let delta = abs(width - previous)
                XCTAssertLessThanOrEqual(
                    delta,
                    maxWidthJump,
                    "the bar's lane never jumps (sample \(index) [\(sample.source)]: previous=\(previous), laneWidth=\(width), delta=\(delta), limit=\(maxWidthJump))"
                )
            }
        }
    }

    // MARK: Probe & frame waiting

    private struct Frame {
        let time: CFTimeInterval
        let pane: CGFloat
        let pageEnd: CGFloat
        let laneEnd: CGFloat
        let windowEnd: CGFloat
    }

    /// Records `duo.laneLeading.constant` and `duo.laneWidth.constant` on each driver tick and
    /// display frame while a slide is being checked.
    @MainActor
    private final class LaneRecorder {
        struct Sample {
            let source: String
            let laneLeading: CGFloat
            let laneWidth: CGFloat
        }

        private let browser: BrowserViewController
        var isRecording = false
        var closeTicks = 0
        var reopenDriverTicks = 0
        private(set) var samples: [Sample] = []

        init(browser: BrowserViewController) {
            self.browser = browser
        }

        func record(source: String) {
            guard isRecording else { return }
            samples.append(
                Sample(
                    source: source,
                    laneLeading: browser.duo.laneLeading.constant,
                    laneWidth: browser.duo.laneWidth.constant
                )
            )
        }
    }

    /// Records the side pane's leading x, the page's trailing edge, and the bar's lane end on
    /// each drawn frame.
    @MainActor
    private final class PaneProbe: NSObject {
        private let browser: BrowserViewController
        private let onTick: (@MainActor () -> Void)?
        private var link: CADisplayLink?
        private(set) var ticks = 0
        private(set) var frames: [Frame] = []

        init(browser: BrowserViewController, onTick: (@MainActor () -> Void)? = nil) {
            self.browser = browser
            self.onTick = onTick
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
            onTick?()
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

    private static func dumpLane(_ samples: [LaneRecorder.Sample], name: String, drawnX: CGFloat, restX: CGFloat) {
        let drawn = String(format: "%.1f", Double(drawnX))
        let rest = String(format: "%.1f", Double(restX))
        print("[slide-turn-trace] \(name) turn drawnX=\(drawn) restX=\(rest)")
        for (index, sample) in samples.enumerated() {
            let leading = String(format: "%.1f", Double(sample.laneLeading))
            let width = String(format: "%.1f", Double(sample.laneWidth))
            print("[slide-turn-trace] \(name) \(index) [\(sample.source)] laneLeading=\(leading) laneWidth=\(width)")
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
