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
