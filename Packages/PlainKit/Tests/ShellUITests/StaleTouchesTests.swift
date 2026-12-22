#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Touches whose end never comes, and the watchers' own part: each lets go of every touch
/// (owner, 2026-12-17 and 12-22, iPhone Duo: no page scrolled after a fold and a lock).
@MainActor @Suite struct StaleTouchesTests {
    private static func watcher(onBar: @escaping (UITouch) -> Bool = { _ in true }, ended: @escaping (Bool) -> Void = { _ in }) -> BarTouchWatcher {
        BarTouchWatcher(onBar: onBar, began: {}, ended: ended)
    }

    @Test(arguments: [true, false]) func theBarWatcherFailsOnceItsTouchIsOver(cancelled: Bool) {
        var ends: [Bool] = []
        let watcher = Self.watcher(ended: { ends.append($0) })
        let touch = UITouch()
        watcher.touchesBegan([touch], with: UIEvent())
        #expect(watcher.state == .possible)
        if cancelled { watcher.touchesCancelled([touch], with: UIEvent()) } else { watcher.touchesEnded([touch], with: UIEvent()) }
        #expect(watcher.state == .failed)
        #expect(ends == [cancelled])
    }

    /// A touch on the page never holds the bar, and the watcher is done with it all the same.
    @Test func aTouchOnThePageEndsTheWatcherToo() {
        var ends = 0
        let watcher = Self.watcher(onBar: { _ in false }, ended: { _ in ends += 1 })
        let touch = UITouch()
        watcher.touchesBegan([touch], with: UIEvent())
        watcher.touchesEnded([touch], with: UIEvent())
        #expect(watcher.state == .failed && ends == 0)
    }

    /// A finger on the bar and one on the page: the bar's hold ends with its own finger, the
    /// watcher only with the last one.
    @Test func theLastFingerEndsTheWatcher() {
        let bar = UITouch(), page = UITouch()
        var ends = 0
        let watcher = Self.watcher(onBar: { $0 === bar }, ended: { _ in ends += 1 })
        watcher.touchesBegan([bar], with: UIEvent())
        watcher.touchesBegan([page], with: UIEvent())
        watcher.touchesEnded([bar], with: UIEvent())
        #expect(ends == 1 && watcher.state == .possible)
        watcher.touchesEnded([page], with: UIEvent())
        #expect(ends == 1 && watcher.state == .failed)
    }

    /// Forgotten on leaving the front: the next press holds the bar again, and ends it once.
    @Test func aForgottenTouchLeavesTheWatcherReady() {
        var ends = 0
        let watcher = Self.watcher(ended: { _ in ends += 1 })
        watcher.touchesBegan([UITouch()], with: UIEvent())
        watcher.forget()
        watcher.cancelTouches()
        #expect(watcher.isEnabled && watcher.state == .possible && ends == 0)
        let next = UITouch()
        watcher.touchesBegan([next], with: UIEvent())
        watcher.touchesEnded([next], with: UIEvent())
        #expect(ends == 1 && watcher.state == .failed)
    }

    /// The gate's hold limit forgets a finger still down: another finger's lift does not end the
    /// watcher under it, so the next press on the bar still holds the gate.
    @Test func aFingerStillDownKeepsTheWatcherAfterTheHoldLimit() {
        let resting = UITouch(), first = UITouch(), second = UITouch()
        var begins = 0, ends = 0
        let watcher = BarTouchWatcher(onBar: { $0 !== resting }, began: { begins += 1 }, ended: { _ in ends += 1 })
        watcher.touchesBegan([resting], with: UIEvent())
        watcher.forget()
        for press in [first, second] {
            watcher.touchesBegan([press], with: UIEvent())
            watcher.touchesEnded([press], with: UIEvent())
            #expect(watcher.state == .possible)
        }
        #expect(begins == 2 && ends == 2)
        watcher.touchesEnded([resting], with: UIEvent())
        #expect(watcher.state == .failed && ends == 2)
    }

    /// A watcher is reset without being called stuck, and a pointer's hover is left alone.
    @Test func watchersAndHoverAreNotStuck() {
        let window = BrowserWindow(frame: .zero)
        var hover: [Bool] = []
        let pointer = HoverProbe()
        pointer.switched = { hover.append($0) }
        window.addGestureRecognizer(pointer)
        window.addGestureRecognizer(Self.watcher())
        #expect(StaleTouches.drop(in: window).isEmpty)
        #expect(hover.isEmpty)
        #expect(window.gestureRecognizers?.allSatisfy(\.isEnabled) == true)
        #expect(!window.fingersDown)
    }

    /// Only what is stuck is reset, wherever it is in the window; the rest is left as it is.
    @Test func onlyStuckGesturesAreReset() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let root = UIView(), leaf = UIView()
        window.addSubview(root)
        root.addSubview(leaf)
        let stuck = Probe(), idle = Probe(), off = Probe()
        root.addGestureRecognizer(stuck)
        leaf.addGestureRecognizer(idle)
        leaf.addGestureRecognizer(off)
        off.isEnabled = false
        stuck.fake = .changed
        #expect(StaleTouches.drop(in: window) == [stuck])
        #expect(stuck.switches == [false, true])
        #expect(idle.switches.isEmpty)
        #expect(!off.isEnabled, "one turned off stays off")
    }

    private final class HoverProbe: UIHoverGestureRecognizer {
        var switched: (Bool) -> Void = { _ in }
        override var state: UIGestureRecognizer.State { get { .changed } set {} }
        override var isEnabled: Bool { didSet { switched(isEnabled) } }
    }

    private final class Probe: UIGestureRecognizer {
        var fake: UIGestureRecognizer.State = .possible
        var switches: [Bool] = []
        override var state: UIGestureRecognizer.State { get { fake } set { fake = newValue } }
        override var isEnabled: Bool { didSet { switches.append(isEnabled) } }
    }
}
#endif
