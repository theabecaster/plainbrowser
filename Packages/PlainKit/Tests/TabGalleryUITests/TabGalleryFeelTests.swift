#if canImport(UIKit)
import UIKit
import XCTest
@testable import TabGalleryUI

/// Scripted fingers for the swipe up into the switcher, traced frame by frame
/// (docs/research/tab-gallery-feel.md). `testTraces` writes one table per script into
/// `PLAIN_FEEL_OUT` and is skipped without it; the other tests guard what the tables showed.
@MainActor
final class TabGalleryFeelTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
    }

    override func tearDown() async throws {
        TransitionTrace.record(false)
        window.isHidden = true
        window = nil
    }

    private func show(_ data: any TabGalleryDataSource) -> TabGalleryViewController {
        let gallery = TabGalleryViewController(dataSource: data)
        window.rootViewController = gallery
        window.makeKeyAndVisible()
        gallery.view.layoutIfNeeded()
        return gallery
    }

    /// A finger's path: its translation at a time, and its end.
    struct Script {
        let name: String
        let duration: TimeInterval
        /// Points, negative up, at `time` seconds from the touch.
        let path: (TimeInterval) -> CGPoint

        func velocity(at time: TimeInterval) -> CGPoint {
            let a = path(max(0, time - 0.016)), b = path(time)
            return CGPoint(x: (b.x - a.x) / 0.016, y: (b.y - a.y) / 0.016)
        }

        static func line(_ name: String, speed: CGFloat, for duration: TimeInterval, drift: CGFloat = 0.2) -> Script {
            Script(name: name, duration: duration) { t in CGPoint(x: drift * speed * t, y: -speed * t) }
        }

        static var all: [Script] { [
            .line("slow", speed: 150, for: 2),
            .line("medium", speed: 500, for: 0.6),
            .line("flick", speed: 1800, for: 0.12),
            // Up, a rest, up again.
            Script(name: "stop-go", duration: 1.3) { t in
                let y: CGFloat = t < 0.4 ? 400 * t : (t < 0.9 ? 160 : 160 + 400 * (t - 0.9))
                return CGPoint(x: 0.2 * y, y: -y)
            },
            // Up, then back down and let go moving down.
            Script(name: "up-down", duration: 1.0) { t in
                let y: CGFloat = t < 0.6 ? 500 * t : 300 - 500 * (t - 0.6)
                return CGPoint(x: 0.2 * y, y: -y)
            },
            // To half way, a rest, let go at rest.
            Script(name: "hold-release", duration: 0.9) { t in
                let y: CGFloat = min(175, 500 * t)
                return CGPoint(x: 0, y: -y)
            },
            // Smoothly up with an eased stop a little past the card's size, where the mapping bends.
            Script(name: "long-ease", duration: 1.6) { t in
                let u = min(1, t / 1.4)
                let y = 520 * u * u * (3 - 2 * u)
                return CGPoint(x: 0.1 * y, y: -y)
            },
        ] }
    }

    /// Moves a transition with a script, one update per display frame, then lets go.
    @MainActor
    final class Finger: NSObject {
        private let script: Script
        private let transition: TabGalleryTransition
        private var start: CFTimeInterval = 0
        private var link: CADisplayLink?
        private(set) var released = false

        init(_ script: Script, on transition: TabGalleryTransition) {
            self.script = script
            self.transition = transition
        }

        func begin() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick(_ link: CADisplayLink) {
            if start == 0 { start = link.timestamp }
            let time = link.timestamp - start
            guard time < script.duration else {
                link.invalidate()
                self.link = nil
                transition.release(velocity: script.velocity(at: script.duration))
                released = true
                return
            }
            transition.track(translation: script.path(time))
        }
    }

    /// Runs one script to its end and returns the trace's table.
    private func trace(_ script: Script, dark: Bool = false) async throws -> String {
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        TransitionTrace.record(true)
        var ended: TabGalleryTransition.End?
        let page = UIView(frame: gallery.view.bounds)
        page.backgroundColor = .systemTeal
        let transition = TabGalleryTransition(
            tabID: data.tabs[2].id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, contentTop: 60, from: .page, crossfades: false
        ) { ended = $0 }
        let finger = Finger(script, on: transition)
        finger.begin()
        let deadline = Date().addingTimeInterval(script.duration + 4)
        while ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(ended, "\(script.name): the run did not end")
        return try XCTUnwrap(TransitionTrace.finished.last, "\(script.name): no trace")
    }

    /// Under a finger the page is where the finger puts it, in the frame it moves: no spring
    /// runs between them and none is left in any layer, so what shows is what was asked, on
    /// every frame, however the frames fall. It used to chase the finger on a 0.06 s spring per
    /// update: about 24 ms behind, at a pace that rippled under a steady finger.
    func testAFingerMovesThePageWithNoSpringBetween() async throws {
        let table = try await trace(Script.all[0])
        let rows = table.split(separator: "\n").dropFirst().filter { !$0.hasPrefix("#") }
            .map { $0.split(separator: ",").map { Double($0) ?? 0 } }
        let tracked = rows.filter { $0[2] == 0 && $0[3] > 0 }
        XCTAssertGreaterThan(tracked.count, 30, "the drag's frames were traced")
        // Columns: 8-11 the page as asked, 12-15 as shown, 16-19 the card under it.
        // "As shown" is the presentation layer, read as each frame starts: with nothing animating
        // it is the page as set when the last frame was drawn, which is this row's "as asked" or
        // the row before's (the finger's update can fall on either side of the read).
        var behind = 0.0, apart = 0.0
        for (index, row) in rows.enumerated() where index > 0 && row[2] == 0 && row[3] > 0 {
            func gap(_ asked: [Double]) -> Double {
                max(abs(row[12] - asked[8]), abs(row[13] - asked[9]), abs(row[14] - asked[10]), abs(row[15] - asked[11]))
            }
            behind = max(behind, min(gap(row), gap(rows[index - 1])))
            apart = max(apart, abs(row[12] - row[16]), abs(row[14] - row[18]))
        }
        XCTAssertLessThan(behind, 0.01, "the page showed \(behind) pt from where the finger put it")
        XCTAssertLessThan(apart, 0.05, "the page and the card under it showed \(apart) pt apart")
    }

    /// The release sets its springs' values itself, frame by frame: no animation is added to the
    /// page or the cards (one would run on its own clock, apart from the rest), and the run ends
    /// on the card.
    func testAReleaseAnimatesNoLayer() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        var ended: TabGalleryTransition.End?
        let page = UIView(frame: gallery.view.bounds)
        let transition = TabGalleryTransition(
            tabID: data.tabs[2].id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, contentTop: 60, from: .page, crossfades: false
        ) { ended = $0 }
        var progress: [CGFloat] = []
        transition.onProgress = { progress.append($0) }
        transition.track(translation: CGPoint(x: 20, y: -220))
        let moving = try XCTUnwrap(page.superview)
        XCTAssertNil(moving.layer.animationKeys(), "a finger's move animates nothing")
        XCTAssertEqual(transition.release(velocity: CGPoint(x: 0, y: -700)), .gallery)
        XCTAssertNil(moving.layer.animationKeys(), "the release animates no layer of the page")
        XCTAssertNil(gallery.scrollView.layer.animationKeys(), "nor of the cards")
        let deadline = Date().addingTimeInterval(4)
        while ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(ended, .gallery)
        XCTAssertEqual(progress.last, 1, "the chrome's progress ends at the end")
        // Every frame drawn reports one; a loaded test host draws few, so only "more than the end".
        XCTAssertGreaterThan(progress.count, 1, "and was told on the way")
        XCTAssertEqual(gallery.scrollView.transform, .identity)
    }

    /// The release goes on from the finger's last frame at its pace: no frame in which the page
    /// stands still, and none that moves it by two frames' worth. (Both happened: springs started
    /// ahead of the frame being drawn stood still for a frame; springs counted in frames stepped
    /// twice into the first.)
    func testTheReleasesFirstFramesKeepThePace() async throws {
        let table = try await trace(Script.all[1])
        let rows = table.split(separator: "\n").dropFirst().filter { !$0.hasPrefix("#") }
            .map { $0.split(separator: ",").map { Double($0) ?? 0 } }
        let release = try XCTUnwrap(rows.firstIndex { $0[2] == 1 })
        try XCTSkipIf(release < 4 || rows.count < release + 6, "too few frames traced")
        let frames = Array(rows[(release - 3)...(release + 5)])
        let length = frames[0][1]
        // A frame the test host dropped moves the page by two frames' worth honestly.
        try XCTSkipIf(zip(frames, frames.dropFirst()).contains { $1[0] - $0[0] > length * 1.5 }, "a frame was dropped")
        // The page's width as shown (column 14) shrinks all the way through a release that opens.
        let steps = zip(frames, frames.dropFirst()).map { $0[14] - $1[14] }
        for index in 1 ..< steps.count - 1 {
            let around = [steps[index - 1], steps[index + 1]]
            XCTAssertGreaterThan(steps[index], 0.4 * around.min()!, "frame \(index) of \(steps): the page stood still")
            XCTAssertLessThan(steps[index], 1.6 * around.max()!, "frame \(index) of \(steps): the page stepped twice")
        }
    }

    /// A turn-around mid-flight (a tap on the moving page) starts from the page as it is set
    /// for the frame being drawn: the turn itself moves nothing, the next frame does. Started
    /// from the clock's "now" instead, it moved the page on by part of a frame twice.
    func testATurnAroundMovesNothingItself() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        var ended: TabGalleryTransition.End?
        let page = UIView(frame: gallery.view.bounds)
        let transition = TabGalleryTransition(
            tabID: data.tabs[2].id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, contentTop: 60, from: .page, crossfades: false
        ) { ended = $0 }
        transition.track(translation: CGPoint(x: 0, y: -220))
        XCTAssertTrue(transition.followsFinger)
        XCTAssertEqual(transition.release(velocity: CGPoint(x: 0, y: -700)), .gallery)
        let moving = try XCTUnwrap(page.superview)
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertNil(ended, "still on its way")
        let before = moving.frame
        transition.reverse()
        XCTAssertEqual(moving.frame, before)
        let deadline = Date().addingTimeInterval(4)
        while ended == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(ended, .page)
    }

    /// A touch that lifts before it moved anything is not a finger's run: nothing reports its
    /// progress, so the shell animates the chrome itself. Nor is a run under Reduce Motion.
    func testOnlyAFingerThatMovedThePageDrivesTheChrome() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        func transition(crossfades: Bool) -> TabGalleryTransition {
            TabGalleryTransition(
                tabID: data.tabs[2].id, gallery: gallery, container: gallery.view,
                snapshot: UIView(frame: gallery.view.bounds), pageFrame: gallery.view.bounds, from: .page,
                crossfades: crossfades
            ) { _ in }
        }
        let untouched = transition(crossfades: false)
        XCTAssertFalse(untouched.followsFinger)
        _ = untouched.release(velocity: CGPoint(x: 0, y: -2000))
        XCTAssertFalse(untouched.followsFinger)
        untouched.cancel()
        let reduced = transition(crossfades: true)
        _ = reduced.track(translation: CGPoint(x: 0, y: -200))
        XCTAssertFalse(reduced.followsFinger)
        reduced.cancel()
    }

    /// A finger that rested before lifting hands on no pace, whatever the recognizer still
    /// reports from its last move: the release decides and starts as from rest.
    func testARestBeforeLiftingHandsOnNoPace() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let transition = TabGalleryTransition(
            tabID: data.tabs[2].id, gallery: gallery, container: gallery.view,
            snapshot: UIView(frame: gallery.view.bounds), pageFrame: gallery.view.bounds, from: .page, crossfades: false
        ) { _ in }
        defer { transition.cancel() }
        // Short of the mark: a flick's speed would open the switcher, a rest does not.
        transition.track(translation: CGPoint(x: 0, y: -40))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(transition.release(velocity: CGPoint(x: 0, y: -900)), .page)
    }

    func testTraces() async throws {
        guard let out = ProcessInfo.processInfo.environment["PLAIN_FEEL_OUT"], !out.isEmpty else {
            throw XCTSkip("set PLAIN_FEEL_OUT to a folder for the tables")
        }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        for script in Script.all {
            let table = try await trace(script)
            try table.write(toFile: "\(out)/\(script.name).csv", atomically: true, encoding: .utf8)
        }
    }
}
#endif
