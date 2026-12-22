import BrowserCore
import DesignSystem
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
        #if DEBUG
        SidePaneDividerMeter.isOnForTests = true
        #endif
    }

    override func tearDown() async throws {
        #if DEBUG
        SpringDriver.debugOnTick = nil
        SidePaneDividerMeter.isOnForTests = false
        #endif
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
            browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        XCTAssertFalse(browser.sidePaneUI.isRequested)
        let probe = await runSlide(browser) {
            _ = browser.openSidePane(.history, cause: .user)
        }
        Self.dump(probe.frames, name: "open")
        #if DEBUG
        Self.dumpTicks(probe.ticks, name: "open")
        #endif
        XCTAssertTrue(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)
        #if DEBUG
        let openOffset = browser.sidePaneUI.controller.map { browser.view.bounds.maxX - $0.view.frame.minX } ?? 0
        Self.checkTicks(probe.ticks, travel: max(probe.travel, openOffset), name: "open")
        #endif
        #if DEBUG
        let openPlace = browser.view.bounds.maxX - openOffset
        Self.check(probe.frames, drawn: probe.ticks.map(\.value), openPlace: openPlace, opening: true, name: "open")
        #else
        Self.check(probe.frames, drawn: nil, openPlace: 0, opening: true, name: "open")
        #endif
        Self.checkJoined(probe.frames, opening: true, name: "open")
        Self.checkMeter(name: "open")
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
            browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        XCTAssertEqual(browser.duo.layout?.sidePaneAvailable, true)

        _ = browser.makeSidePaneIfNeeded()
        browser.setSidePane(open: false, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)

        browser.setSidePane(open: true, section: .history, flicked: false, animated: false, cause: .user)
        browser.view.layoutIfNeeded()
        await waitFrames(5)
        let paneView = try XCTUnwrap(browser.sidePaneUI.controller?.view)
        guard !paneView.isHidden else {
            XCTFail("expected side pane view to be visible")
            throw XCTSkip("side pane view is hidden")
        }
        #if DEBUG
        let openOffset = browser.view.bounds.maxX - paneView.frame.minX
        #endif

        let probe = await runSlide(browser) {
            _ = browser.closeSidePane(animated: true, cause: .user)
        }
        Self.dump(probe.frames, name: "close")
        #if DEBUG
        Self.dumpTicks(probe.ticks, name: "close")
        #endif
        XCTAssertFalse(browser.sidePaneUI.isRequested)
        XCTAssertFalse(browser.sidePaneUI.isAnimating)
        #if DEBUG
        Self.checkTicks(probe.ticks, travel: max(probe.travel, openOffset), name: "close")
        #endif
        #if DEBUG
        let openPlace = browser.view.bounds.maxX - openOffset
        Self.check(probe.frames, drawn: probe.ticks.map(\.value), openPlace: openPlace, opening: false, name: "close")
        #else
        Self.check(probe.frames, drawn: nil, openPlace: 0, opening: false, name: "close")
        #endif
        Self.checkJoined(probe.frames, opening: false, name: "close")
        Self.checkMeter(name: "close")
    }

    // MARK: Probe & checks

    private struct Frame {
        let time: CFTimeInterval
        let pane: CGFloat
        let pageEnd: CGFloat
        let laneEnd: CGFloat
        let windowEnd: CGFloat
        let animating: Bool
        let stalled: Bool
        /// How many slide driver ticks had run when the sample was taken (Debug builds; 0 otherwise).
        let drawnSoFar: Int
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
        #if DEBUG
        private(set) var ticks: [SpringDriver.DebugTick] = []

        var travel: CGFloat {
            guard let first = frames.first?.pane, let last = frames.last?.pane else { return 0 }
            return abs(first - last)
        }
        #endif

        init(browser: BrowserViewController) {
            self.browser = browser
        }

        func start() {
            guard link == nil else { return }
            #if DEBUG
            SpringDriver.debugOnTick = { [weak self] driver, tick in
                guard let self, driver === self.browser.sidePaneUI.slideDriver else { return }
                self.ticks.append(tick)
            }
            #endif
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            #if DEBUG
            SpringDriver.debugOnTick = nil
            #endif
            link?.invalidate()
            link = nil
        }

        @objc private func tick(_ link: CADisplayLink) {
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
            let animating = browser.sidePaneUI.isAnimating
            var didStall = false
            #if DEBUG
            let drawnSoFar = ticks.count
            #else
            let drawnSoFar = 0
            #endif
            if let first = frames.first?.pane, abs(x - first) > 0.5 {
                movingTicks += 1
                if movingTicks == 2, !stalled {
                    stalled = true
                    didStall = true
                }
            }
            frames.append(
                Frame(
                    time: link.timestamp,
                    pane: x,
                    pageEnd: pageEnd,
                    laneEnd: laneEnd,
                    windowEnd: windowEnd,
                    animating: animating,
                    stalled: didStall,
                    drawnSoFar: drawnSoFar
                )
            )
            if didStall {
                let end = CACurrentMediaTime() + 0.3
                while CACurrentMediaTime() < end {}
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
        #if DEBUG
        SidePaneDividerMeter.resetLastReport()
        #endif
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

    private static func dump(_ frames: [Frame], name: String) {
        guard let firstTime = frames.first?.time else { return }
        for (index, frame) in frames.enumerated() {
            let t = String(format: "%.4f", frame.time - firstTime)
            let pane = String(format: "%.1f", Double(frame.pane))
            let pageEnd = String(format: "%.1f", Double(frame.pageEnd))
            let laneEnd = String(format: "%.1f", Double(frame.laneEnd))
            print("[slide-trace] \(name) \(index) t=\(t) pane=\(pane) pageEnd=\(pageEnd) laneEnd=\(laneEnd) stall=\(frame.stalled)")
        }
    }

    #if DEBUG
    private static func dumpTicks(_ ticks: [SpringDriver.DebugTick], name: String) {
        guard let firstTime = ticks.first?.time else { return }
        for (index, tick) in ticks.enumerated() {
            let t = String(format: "%.4f", tick.time - firstTime)
            let springTime = String(format: "%.4f", tick.springTime)
            let step = String(format: "%.4f", tick.springStep)
            let value = String(format: "%.1f", Double(tick.value))
            let prev = String(format: "%.1f", Double(tick.previousValue))
            print("[slide-tick] \(name) \(index) t=\(t) springTime=\(springTime) step=\(step) value=\(value) prev=\(prev) capped=\(tick.capped) first=\(tick.first)")
        }
    }

    private static func checkTicks(_ ticks: [SpringDriver.DebugTick], travel: CGFloat, name: String) {
        XCTAssertGreaterThanOrEqual(
            ticks.count,
            8,
            "\(name): the slide runs on a frame-capped driver clock (driver ticks logged)"
        )
        guard let firstTime = ticks.first?.time else { return }

        // Top speed of a 0.35 s spring with no bounce over `travel`: v_max = travel * (2 * pi / 0.35) / e.
        let maxSpeed = Double(travel) * 2 * .pi / 0.35 / M_E
        let cappedStep = 1.0 / 30

        for (index, tick) in ticks.enumerated() where !tick.first {
            let t = String(format: "%.4f", tick.time - firstTime)
            let step = String(format: "%.4f", tick.springStep)
            let value = String(format: "%.1f", Double(tick.value))
            let prev = String(format: "%.1f", Double(tick.previousValue))
            XCTAssertLessThanOrEqual(
                tick.springStep,
                cappedStep + 1e-4,
                "\(name): tick \(index) step in spring time is at most one capped frame (t=\(t), springStep=\(step), value=\(value), previousValue=\(prev))"
            )
            let moved = Double(abs(tick.value - tick.previousValue))
            let allowed = maxSpeed * tick.springStep + 0.5
            XCTAssertLessThanOrEqual(
                moved,
                allowed,
                "\(name): tick \(index) value step within spring top speed (t=\(t), springStep=\(step), value=\(value), previousValue=\(prev), moved=\(String(format: "%.1f", moved)), allowed=\(String(format: "%.1f", allowed)))"
            )
        }

        XCTAssertTrue(
            ticks.contains { $0.capped },
            "\(name): expected at least one capped tick (the stall reached the driver)"
        )
        if let firstCapped = ticks.first(where: { $0.capped }) {
            XCTAssertEqual(
                firstCapped.springStep,
                cappedStep,
                accuracy: 1e-3,
                "\(name): first capped tick advances a single capped step (springStep=\(String(format: "%.4f", firstCapped.springStep)))"
            )
        }
    }
    #endif

    /// - Parameters:
    ///   - drawn: the slide driver's value on each of its ticks (Debug builds), nil without them.
    ///   - openPlace: the pane's leading x when open. The driver's value is the pane's offset from
    ///     it, so a sample at `pane` shows a tick whose value is `pane - openPlace`.
    private static func check(_ frames: [Frame], drawn: [CGFloat]?, openPlace: CGFloat, opening: Bool, name: String) {
        let samples = frames.map(\.pane)
        XCTAssertGreaterThanOrEqual(samples.count, 8, "\(name): frames sampled (\(samples.count))")
        guard samples.count >= 2, let first = samples.first, let last = samples.last else { return }

        let travel = abs(first - last)
        XCTAssertGreaterThan(travel, 100, "\(name): travel (\(travel)) from \(first) to \(last)")

        // The driver tick each sample shows. On a busy Mac the probe's display link misses frames
        // the driver's update link still draws (seen on test Mac 1 at a load of 30 to 54: one sample
        // pair spanned four driver ticks, two of them capped). Those frames are checked tick by tick
        // in `checkTicks`; here a pair is held to a frame's limit only when the probe saw the two
        // ticks it spans one after the other. Every sample must show a place the driver had drawn by
        // then, so a slide moved by anything but the driver (a jump by the wall clock outside it)
        // still fails.
        let shown = drawn.flatMap { shownTicks(frames, drawn: $0, openPlace: openPlace, name: name) }

        // The slide's clock advances at most 1/30 s per drawn frame. At this spring's peak speed
        // (about 6.6 travel per second) that is under 0.22 of the travel per driver tick; a sample
        // pair right after the stall may also hold the stalled frame's own step, so it gets 0.5.
        // A slide that catches up by the wall clock covers most of what is left: about 0.75 with a
        // 150 ms stall, more with 300 ms.
        for index in 1..<samples.count {
            let a = samples[index - 1]
            let b = samples[index]
            let step = opening ? a - b : b - a
            XCTAssertGreaterThanOrEqual(
                step,
                -0.5,
                "\(name): frame \(index) never steps backward (a=\(a), b=\(b), step=\(step), travel=\(travel))"
            )
            if let shown, shown[index] - shown[index - 1] > 1 { continue }
            let limit: CGFloat = frames[index - 1].stalled ? 0.5 : 0.3
            XCTAssertLessThanOrEqual(
                step,
                limit * travel,
                "\(name): frame \(index) no frame covers more than \(Int(limit * 100))% of the travel (a=\(a), b=\(b), step=\(step), travel=\(travel), ticks=\(shown.map { "\($0[index - 1])->\($0[index])" } ?? "n/a"))"
            )
        }
    }

    /// The index of the driver tick each sample shows, nil (and a failure) when a sample shows a
    /// place the driver had not drawn by then. Only ticks that had run when the sample was taken
    /// count (a pane that jumps ahead to where the driver gets later fails). Ties near rest go to
    /// the earliest tick not before the last one.
    private static func shownTicks(_ frames: [Frame], drawn: [CGFloat], openPlace: CGFloat, name: String) -> [Int]? {
        guard !drawn.isEmpty else {
            XCTFail("\(name): no driver ticks to match samples to")
            return nil
        }
        var shown: [Int] = []
        var last = 0
        for (index, frame) in frames.enumerated() {
            let value = frame.pane - openPlace
            // A sample taken before the first tick shows the start, which is the first tick's value.
            let ran = min(max(frame.drawnSoFar, 1), drawn.count)
            let matches = (0..<ran).filter { abs(drawn[$0] - value) <= 0.75 }
            guard let match = matches.first(where: { $0 >= last }) ?? matches.last else {
                XCTFail(
                    "\(name): frame \(index) shows a place the driver had not drawn (pane=\(frame.pane), offset=\(value), ticks run=\(frame.drawnSoFar))"
                )
                return nil
            }
            shown.append(match)
            last = match
        }
        return shown
    }

    private static func checkMeter(name: String) {
        #if DEBUG
        let report = SidePaneDividerMeter.lastReport
        XCTAssertNotNil(report, "\(name): expected divider meter report")
        guard let report else { return }
        let p95 = String(format: "%.2f", report.workP95Ms)
        let max = String(format: "%.2f", report.workMaxMs)
        let worst = SidePaneDividerMeter.lastWorks
            .enumerated()
            .sorted { $0.element > $1.element }
            .prefix(3)
            .map { "#\($0.offset):\(String(format: "%.2f", $0.element))" }
            .joined(separator: ",")
        print(
            "[slide-meter] \(name) frames=\(report.frames) workP95Ms=\(p95) workMaxMs=\(max) worst=\(worst) worstParts="
                + (SidePaneDividerMeter.lastWorstParts.map {
                    "frame=#\($0.frame),transformMs=\(String(format: "%.2f", $0.transformMs)),laneMs=\(String(format: "%.2f", $0.laneMs)),layoutMs=\(String(format: "%.2f", $0.layoutMs)),wallMs=\(String(format: "%.2f", $0.wallMs)),cpuMs=\(String(format: "%.2f", $0.cpuMs))"
                } ?? "none")
        )
        // The wall-clock work time is printed, not checked: on a busy Mac it holds the time the
        // main thread waited for a core (test Mac 1 at a load of 28: 75 ms of wall time, 5.2 ms of
        // CPU). The check is on each frame's own CPU time. Measured on loaded test Macs, the
        // slide's frames use at most about 8 ms; 16 ms (one 60 Hz frame) leaves twice that and still
        // fails a frame whose own work would drop a frame.
        let cpus = SidePaneDividerMeter.lastCPUs
        let cpuMax = cpus.max() ?? 0
        print(
            "[slide-meter] \(name) wallMaxMs=\(max) (printed, not checked) cpuMaxMs=\(String(format: "%.2f", cpuMax)) cpuFrames=\(cpus.count)"
        )
        XCTAssertFalse(cpus.isEmpty, "\(name): expected the slide's frames to record their CPU time")
        XCTAssertLessThan(
            cpuMax,
            Self.slideFrameCPULimitMs,
            "\(name): a slide frame's own work (CPU \(String(format: "%.2f", cpuMax)) ms) stays under one 60 Hz frame"
        )
        #endif
    }

    /// One 60 Hz frame, in milliseconds: about twice the most CPU a slide frame used on a loaded
    /// test Mac (see `checkMeter`).
    private static let slideFrameCPULimitMs: Double = 16

    private static func checkJoined(_ frames: [Frame], opening: Bool, name: String) {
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

        let moving: [(offset: Int, element: Frame)]
        if let first = frames.first, let start = frames.firstIndex(where: { abs($0.pane - first.pane) > 0.5 }) {
            moving = Array(frames.enumerated().dropFirst(start))
        } else {
            moving = []
        }

        let inside = moving.filter { $0.element.pane >= 0 && $0.element.pane < $0.element.windowEnd }
        XCTAssertGreaterThanOrEqual(
            inside.count,
            2,
            "\(name): expected frames with pane inside window (count=\(inside.count))"
        )

        if opening {
            let sliding = inside.filter { $0.element.animating }
            XCTAssertFalse(sliding.isEmpty, "\(name): expected animating frames with pane inside window")
            for (index, frame) in sliding {
                XCTAssertEqual(
                    frame.pageEnd,
                    frame.windowEnd,
                    accuracy: 0.5,
                    "\(name): frame \(index) page stays wide while opening (pane=\(frame.pane), pageEnd=\(frame.pageEnd), windowEnd=\(frame.windowEnd))"
                )
            }
        } else {
            for (index, frame) in moving {
                XCTAssertEqual(
                    frame.pageEnd,
                    frame.windowEnd,
                    accuracy: 0.5,
                    "\(name): frame \(index) page stays wide while closing (pane=\(frame.pane), pageEnd=\(frame.pageEnd), windowEnd=\(frame.windowEnd))"
                )
            }
        }

        if let first = inside.first?.element, let last = inside.last?.element {
            let span = last.pane - first.pane
            XCTAssertGreaterThan(
                abs(span),
                100,
                "\(name): expected pane travel inside window (first=\(first.pane), last=\(last.pane), span=\(span))"
            )
            if abs(span) > 0.001 {
                for (index, frame) in inside {
                    let t = (frame.pane - first.pane) / span
                    let expected = first.laneEnd + (last.laneEnd - first.laneEnd) * t
                    XCTAssertEqual(
                        frame.laneEnd,
                        expected,
                        accuracy: 0.75,
                        "\(name): frame \(index) lane follows pane linearly (pane=\(frame.pane), laneEnd=\(frame.laneEnd), expected=\(expected), first=(\(first.pane), \(first.laneEnd)), last=(\(last.pane), \(last.laneEnd)))"
                    )
                }
            }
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
