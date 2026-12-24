@testable import FeatureUI
import Synchronization
import UIKit
import XCTest

/// The launch splash's renderer is built and run off the main thread while the app lays itself
/// out. A Core Animation transaction that commits off the main thread, begun by hand or opened by
/// itself when a layer's property is set, lays out every window of the app there, where Auto
/// Layout raises. So the renderer may open none, not even one that commits as its thread ends.
///
/// Core Animation keeps what a thread marked for layout with that thread's transaction. What is
/// still marked when a transaction has ended goes to the next one to commit, on any thread. So
/// each test marks a layer late in a commit of the main thread, after that commit's own layout,
/// then keeps the main thread busy: the next commit, wherever it is, lays the layer out.
@MainActor
final class SplashOffMainTests: XCTestCase {
    /// Counts the times it is laid out off the main thread. A bare layer, not a view: a view's
    /// `layoutSubviews` belongs to the main actor, and this must count, not crash.
    private nonisolated final class Probe: CALayer {
        static let offMain = Atomic(0)

        override func layoutSublayers() {
            if !Thread.isMainThread { Self.offMain.add(1, ordering: .relaxed) }
        }
    }

    private var window: UIWindow!
    private var probe: Probe!

    /// Calls back at the display's refreshes: a window is attached to the screen some refreshes
    /// after it is shown, and until then no commit reaches it.
    private final class Refreshes: NSObject {
        private var left: Int
        private var done: CheckedContinuation<Void, Never>?

        private init(_ count: Int) { left = count }

        static func pass(_ count: Int) async {
            let refreshes = Refreshes(count)
            let link = CADisplayLink(target: refreshes, selector: #selector(tick))
            await withCheckedContinuation {
                refreshes.done = $0
                link.add(to: .main, forMode: .common)
            }
            link.invalidate()
        }

        @objc private func tick() {
            left -= 1
            guard left <= 0, let done else { return }
            self.done = nil
            done.resume()
        }
    }

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for _ in 0..<600 where scene.activationState != .foregroundActive { await Refreshes.pass(1) }
        XCTAssertEqual(scene.activationState, .foregroundActive)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        probe = Probe()
        probe.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        window.layer.addSublayer(probe)
        window.isHidden = false
        await Refreshes.pass(5)
        // The app's own windows too: nothing of theirs may be pending when a thread commits.
        CATransaction.flush()
        Probe.offMain.store(0, ordering: .relaxed)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        probe = nil
    }

    /// Marks `layer` for layout and leaves it to the next commit on any thread. UIKit's own way
    /// to run code late in a commit; it is not public, and only this test calls it.
    private func leavePending(_ layer: CALayer, changing change: @escaping () -> Void = {}) throws {
        typealias Add = @convention(c) (AnyClass, Selector, @escaping @convention(block) () -> Void, Int32) -> Void
        let add = NSSelectorFromString("addCommitHandler:forPhase:")
        let method = try XCTUnwrap(class_getClassMethod(CATransaction.self, add))
        let afterLayout: Int32 = 1
        var ran = false
        CATransaction.flush()
        CATransaction.begin()
        layer.setNeedsLayout()
        unsafeBitCast(method_getImplementation(method), to: Add.self)(CATransaction.self, add, {
            ran = true
            change()
            layer.setNeedsLayout()
        }, afterLayout)
        CATransaction.commit()
        CATransaction.flush()
        XCTAssertTrue(ran)
    }

    /// Runs `body` on a thread of its own and returns once that thread is gone, with what it
    /// commits as it ends. The main thread waits here, so it lays nothing out meanwhile. Not on
    /// the main actor: the thread's closure would be too, and Swift would stop it.
    private nonisolated func onAnEndingThread(_ body: @escaping @Sendable () -> Void) {
        final class Work: Sendable {
            let body: @Sendable () -> Void
            init(_ body: @escaping @Sendable () -> Void) { self.body = body }
        }
        var thread: pthread_t?
        let made = pthread_create(&thread, nil, { raw in
            let work = Unmanaged<Work>.fromOpaque(raw).takeRetainedValue()
            autoreleasepool { work.body() }
            return nil
        }, Unmanaged.passRetained(Work(body)).toOpaque())
        XCTAssertEqual(made, 0)
        if let thread { pthread_join(thread, nil) }
    }

    private func kit() throws -> SplashKit {
        try SplashKit(art: { SplashArt.draw(theme: .dawn, scale: 2) })
    }

    /// Gives the thread the only reference to the layer, so the last one is let go there.
    private final class Handoff: Sendable {
        private let layer: Mutex<SplashLayer?>
        init(_ layer: SplashLayer) { self.layer = Mutex(layer) }
        func take() -> SplashLayer { layer.withLock { $0.take()! } }
    }

    private let layout = SplashLayout(size: CGSize(width: 402, height: 874), scale: 2)

    /// The test's own check: a transaction left open on a thread does lay out the app's views.
    func testATransactionOffTheMainThreadLaysOutTheApp() throws {
        try leavePending(probe)
        onAnEndingThread { CALayer().opacity = 0.5 }
        XCTAssertGreaterThan(Probe.offMain.load(ordering: .relaxed), 0)
    }

    /// Set up with no animation of its own: the swap to the first frame is one frame.
    func testANewLayerAnimatesNothing() {
        XCTAssertNil(SplashLayer(layout: layout).metal.animationKeys())
    }

    /// Made, and let go, on its thread.
    func testMakingTheRendererLaysNothingOutOffTheMainThread() throws {
        let kit = try kit(), layout = layout
        let failure = Mutex<String?>(nil)
        for _ in 0..<20 {
            let wanted = SplashFlag(), handoff = Handoff(SplashLayer(layout: layout))
            try leavePending(probe)
            onAnEndingThread {
                do {
                    _ = try SplashRenderer.make(surface: handoff.take(), kit: kit, layout: layout, t0: CACurrentMediaTime() + 60, slow: 1, wanted: wanted) { _ in }
                } catch {
                    failure.withLock { $0 = String(describing: error) }
                }
            }
            XCTAssertNil(failure.withLock { $0 })
            XCTAssertEqual(Probe.offMain.load(ordering: .relaxed), 0)
        }
    }

    /// Nothing but its owner keeps the layer: once the main thread has let it go, it is gone.
    func testTheLayerGoesWithItsRenderer() throws {
        let kit = try kit(), layout = layout, wanted = SplashFlag()
        weak var layer: CAMetalLayer?
        // The pool: the main thread keeps nothing of the layer, so the thread has the last of it.
        let handoff = autoreleasepool {
            let surface = SplashLayer(layout: layout)
            layer = surface.metal
            return Handoff(surface)
        }
        onAnEndingThread {
            _ = try? SplashRenderer.make(surface: handoff.take(), kit: kit, layout: layout, t0: CACurrentMediaTime() + 60, slow: 1, wanted: wanted) { _ in }
        }
        XCTAssertNotNil(layer, "let go off the main thread")
        // The GPU may still have the frame that `make` drew.
        let deadline = Date().addingTimeInterval(5)
        while layer != nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertNil(layer)
    }

    /// As at launch: views with constraints, already used by the main thread, that need layout.
    /// Off the main thread Auto Layout raises, which ends the test's app.
    func testMakingTheRendererWhileConstraintsArePending() throws {
        let kit = try kit(), layout = layout
        let host = try XCTUnwrap(window.rootViewController?.view)
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(box)
        let width = box.widthAnchor.constraint(equalToConstant: 10)
        NSLayoutConstraint.activate([
            width, box.heightAnchor.constraint(equalToConstant: 10),
            box.leadingAnchor.constraint(equalTo: host.leadingAnchor), box.topAnchor.constraint(equalTo: host.topAnchor),
        ])
        host.layoutIfNeeded()
        let failure = Mutex<String?>(nil)
        for i in 1...20 {
            try leavePending(host.layer) { width.constant = CGFloat(10 + i) }
            let wanted = SplashFlag(), handoff = Handoff(SplashLayer(layout: layout))
            onAnEndingThread {
                do {
                    _ = try SplashRenderer.make(surface: handoff.take(), kit: kit, layout: layout, t0: CACurrentMediaTime() + 60, slow: 1, wanted: wanted) { _ in }
                } catch {
                    failure.withLock { $0 = String(describing: error) }
                }
            }
            XCTAssertNil(failure.withLock { $0 })
            host.layoutIfNeeded()
            XCTAssertEqual(box.bounds.width, CGFloat(10 + i))
        }
    }

    /// The render thread, from its start to its end: the dive runs out, or is stopped, and the
    /// thread frees what it had.
    func testTheRenderThreadLaysNothingOut() throws {
        let kit = try kit()
        let never = DispatchSemaphore(value: 0)
        // Run to its end, stopped at once, stopped after a few frames.
        for stop in [nil, 0, 0.1, nil, 0, 0.1] as [Double?] {
            let finished = DispatchSemaphore(value: 0)
            var renderer: SplashRenderer? = try SplashRenderer.make(
                surface: SplashLayer(layout: layout), kit: kit, layout: layout, t0: CACurrentMediaTime(), slow: 1, wanted: SplashFlag()
            ) { _ in finished.signal() }
            let layer = try XCTUnwrap(renderer?.layer)
            CATransaction.begin()
            window.layer.addSublayer(layer)
            renderer?.presentFirstFrame()
            CATransaction.commit()
            CATransaction.flush()
            // Pending before the thread is there, and from here the main thread is busy.
            try leavePending(probe)
            renderer?.start()
            if let stop {
                _ = never.wait(timeout: .now() + stop)
                renderer?.cancel()
            }
            // The thread's side has the last reference to the renderer.
            renderer = nil
            XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
            // The report comes 0.1 s after the thread's last work; a little more for its end.
            _ = never.wait(timeout: .now() + 0.1)
            XCTAssertEqual(Probe.offMain.load(ordering: .relaxed), 0)
            layer.removeFromSuperlayer()
        }
    }
}
