#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Touches whose end never comes, and the watchers' own part: each lets go of every touch.
@MainActor @Suite struct StaleTouchesTests {
    private static func watcher(onBar: @escaping (UITouch) -> Bool = { _ in true }, ended: @escaping (Bool) -> Void = { _ in }) -> BarTouchWatcher {
        BarTouchWatcher(onBar: onBar, began: {}, ended: ended)
    }

    /// What the app needs of a watcher once its touches are over: it holds none, and it is ready
    /// for the next press. (`.failed` itself passes: UIKit takes the watcher back to possible.)
    private static func isReady(_ watcher: BarTouchWatcher) -> Bool {
        watcher.received.isEmpty && watcher.isEnabled && watcher.state == .possible
    }

    private static func window(with watcher: BarTouchWatcher) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        window.addGestureRecognizer(watcher)
        return window
    }

    /// Two presses one after the other: each one holds the bar once and lets go of it once.
    @Test(arguments: [true, false]) func eachPressIsHeardAndLetGo(cancelled: Bool) {
        var begins = 0, ends: [Bool] = []
        let watcher = BarTouchWatcher(onBar: { _ in true }, began: { begins += 1 }, ended: { ends.append($0) })
        let window = Self.window(with: watcher)
        for press in 1 ... 2 {
            let touch = UITouch()
            watcher.touchesBegan([touch], with: UIEvent())
            #expect(watcher.received == [touch])
            if cancelled { watcher.touchesCancelled([touch], with: UIEvent()) } else { watcher.touchesEnded([touch], with: UIEvent()) }
            #expect(Self.isReady(watcher))
            #expect(begins == press && ends == Array(repeating: cancelled, count: press))
        }
        withExtendedLifetime(window) {}
    }

    /// A touch on the page never holds the bar, and the watcher keeps nothing of it.
    @Test func aTouchOnThePageIsLetGoToo() {
        var ends = 0
        let watcher = Self.watcher(onBar: { _ in false }, ended: { _ in ends += 1 })
        let window = Self.window(with: watcher)
        let touch = UITouch()
        watcher.touchesBegan([touch], with: UIEvent())
        watcher.touchesEnded([touch], with: UIEvent())
        #expect(Self.isReady(watcher))
        #expect(ends == 0)
        withExtendedLifetime(window) {}
    }

    /// A finger on the bar and one on the page: the bar's hold ends with its own finger, and the
    /// page's is waited for.
    @Test func eachFingerIsLetGoOnItsOwn() {
        let bar = UITouch(), page = UITouch()
        var ends = 0
        let watcher = Self.watcher(onBar: { $0 === bar }, ended: { _ in ends += 1 })
        let window = Self.window(with: watcher)
        watcher.touchesBegan([bar], with: UIEvent())
        watcher.touchesBegan([page], with: UIEvent())
        watcher.touchesEnded([bar], with: UIEvent())
        #expect(ends == 1 && watcher.received == [page])
        watcher.touchesEnded([page], with: UIEvent())
        #expect(Self.isReady(watcher))
        #expect(ends == 1)
        withExtendedLifetime(window) {}
    }

    /// Left without its end, then the app leaves the front: the watcher holds nothing, and the next
    /// press holds the bar and ends once.
    @Test func aLostTouchLeavesTheWatcherReady() {
        var ends = 0
        let watcher = Self.watcher(ended: { _ in ends += 1 })
        let window = Self.window(with: watcher)
        watcher.touchesBegan([UITouch()], with: UIEvent())
        watcher.forget()
        watcher.letGo()
        #expect(Self.isReady(watcher))
        #expect(ends == 0)
        let next = UITouch()
        watcher.touchesBegan([next], with: UIEvent())
        watcher.touchesEnded([next], with: UIEvent())
        #expect(ends == 1 && watcher.received.isEmpty)
        withExtendedLifetime(window) {}
    }

    /// The gate's hold limit forgets a finger still down: other presses are heard all the same, and
    /// the resting finger is waited for.
    @Test func aFingerStillDownKeepsTheWatcherAfterTheHoldLimit() {
        let resting = UITouch()
        var begins = 0, ends = 0
        let watcher = BarTouchWatcher(onBar: { $0 !== resting }, began: { begins += 1 }, ended: { _ in ends += 1 })
        watcher.touchesBegan([resting], with: UIEvent())
        watcher.forget()
        for press in [UITouch(), UITouch()] {
            watcher.touchesBegan([press], with: UIEvent())
            watcher.touchesEnded([press], with: UIEvent())
            #expect(watcher.received == [resting])
        }
        #expect(begins == 2 && ends == 2)
        watcher.touchesEnded([resting], with: UIEvent())
        #expect(watcher.received.isEmpty && ends == 2)
    }

    // A finger still down when a watcher lets go (`letGo`), lifting later under a new one: the old
    // lift changes nothing, whether UIKit still delivers it or not, and each end is heard once.

    @Test func theBarWatcherDoesNotMistakeAnOldLiftForANewOne() {
        let old = UITouch(), new = UITouch()
        var begins = 0, ends: [Bool] = []
        let watcher = BarTouchWatcher(onBar: { _ in true }, began: { begins += 1 }, ended: { ends.append($0) })
        let window = Self.window(with: watcher)
        watcher.touchesBegan([old], with: UIEvent())
        watcher.letGo()
        // UIKit's own reset, whenever it comes, says nothing more.
        watcher.reset()
        #expect(Self.isReady(watcher))
        #expect(begins == 1 && ends == [true])
        watcher.touchesBegan([new], with: UIEvent())
        watcher.touchesEnded([old], with: UIEvent())
        #expect(begins == 2 && ends == [true] && watcher.received == [new])
        watcher.touchesEnded([new], with: UIEvent())
        watcher.touchesEnded([old], with: UIEvent())
        #expect(begins == 2 && ends == [true, false] && watcher.received.isEmpty)
        withExtendedLifetime(window) {}
    }

    @Test func theBarTrackerDoesNotMistakeAnOldLiftForANewOne() {
        let old = UITouch(), new = UITouch()
        var downs = 0, lifts = 0, moved: [UITouch] = []
        let tracker = BarTouchTracker()
        tracker.onDown = { _ in downs += 1 }
        tracker.onLift = { lifts += 1 }
        tracker.onMove = { moved.append($0) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        window.addGestureRecognizer(tracker)
        tracker.touchesBegan([old], with: UIEvent())
        tracker.letGo()
        tracker.reset()
        #expect(downs == 1 && lifts == 1 && !tracker.isDown)
        // Its lift with no finger known, then under a new one.
        tracker.touchesEnded([old], with: UIEvent())
        #expect(lifts == 1)
        tracker.touchesBegan([new], with: UIEvent())
        tracker.touchesMoved([old], with: UIEvent())
        tracker.touchesEnded([old], with: UIEvent())
        #expect(downs == 2 && lifts == 1 && tracker.isDown && moved.isEmpty)
        tracker.touchesEnded([new], with: UIEvent())
        #expect(lifts == 2 && !tracker.isDown)
        withExtendedLifetime(window) {}
    }

    @Test func theScreenTrackerDoesNotMistakeAnOldLiftForANewOne() {
        let old = UITouch(), new = UITouch()
        let tracker = ScreenTouchTracker()
        tracker.touchesBegan([old], with: UIEvent())
        tracker.letGo()
        #expect(!tracker.isDown)
        tracker.touchesBegan([new], with: UIEvent())
        tracker.touchesEnded([old], with: UIEvent())
        #expect(tracker.isDown)
        tracker.touchesEnded([new], with: UIEvent())
        #expect(!tracker.isDown)
    }

    @Test func theActivityWatcherDoesNotCountAnOldLift() {
        let old = UITouch(), new = UITouch()
        var actions = 0
        let watcher = PersonActivityWatcher()
        watcher.onAction = { actions += 1 }
        watcher.touchesBegan([old], with: UIEvent())
        watcher.letGo()
        #expect(actions == 0)
        watcher.touchesBegan([new], with: UIEvent())
        watcher.touchesEnded([old], with: UIEvent())
        #expect(actions == 0)
        watcher.touchesEnded([new], with: UIEvent())
        #expect(actions == 1)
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

    /// The line a freeze leaves: what is held over the finger, active ones first, by name; nothing
    /// from beside it, nothing at rest, and no line when nothing is held.
    @Test func theLineNamesWhatIsHeldOverTheFinger() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let root = UIView(), leaf = UIView(), beside = UIView()
        window.addSubview(root)
        root.addSubview(leaf)
        root.addSubview(beside)
        let swipe = Probe(), idle = Probe(), over = Probe(), other = Probe()
        swipe.name = "Reader back"
        swipe.fake = .changed
        swipe.touches = 1
        over.fake = .failed
        over.touches = 1
        other.fake = .changed
        root.addGestureRecognizer(swipe)
        leaf.addGestureRecognizer(idle)
        leaf.addGestureRecognizer(over)
        beside.addGestureRecognizer(other)
        let held = StaleTouches.heldGestures(over: [leaf])
        #expect(held == [over, swipe])
        #expect(StaleTouches.heldGestures(over: [leaf, beside]) == [over, swipe, other], "two fingers, each gesture once")
        #expect(StaleTouches.heldLine(held, silence: nil)
            == "touch down over a held touch: no older finger; 2 held: Probe \"Reader back\" on UIView, state 2, touches 1; "
                + "Probe on UIView, state 5, touches 1")
        #expect(StaleTouches.heldLine([], silence: nil) == nil)
        #expect(StaleTouches.heldLine([], silence: 2) == nil, "a second finger soon after the first")
        #expect(StaleTouches.heldLine([], silence: 30)
            == "touch down over a held touch: an older finger silent for over 10 s; no gesture held")
    }

    /// What a finger that comes down finds held: nothing while an older finger is live, at rest or
    /// lifting in the same event, or when the finger is another window's.
    @Test func aLiveFingersGestureIsNotCalledHeld() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let page = UIView()
        window.addSubview(page)
        let swipe = Probe()
        swipe.fake = .changed
        swipe.touches = 1
        window.addGestureRecognizer(swipe)
        let down = Finger(.began, on: page)
        for phase: UITouch.Phase in [.stationary, .moved, .ended, .cancelled] {
            let found = try #require(StaleTouches.held(at: Fingers([down, Finger(phase, on: page, at: 59)], at: 60), of: window))
            #expect(found.gestures.isEmpty, "an older finger: \(phase.rawValue)")
            #expect(StaleTouches.heldLine(found.gestures, silence: found.silence) == nil)
        }
        #expect(StaleTouches.held(at: Fingers([Finger(.moved, on: page, at: 60)], at: 60), of: window) == nil, "no finger comes down")
        #expect(StaleTouches.held(at: Fingers([down], at: 60), of: UIWindow()) == nil, "another window's finger")
        let silent = try #require(StaleTouches.held(at: Fingers([down, Finger(.stationary, on: page, at: 30)], at: 60), of: window))
        #expect(silent.gestures == [swipe] && silent.silence == 30)
        let alone = try #require(StaleTouches.held(at: Fingers([down], at: 60), of: window))
        #expect(alone.gestures == [swipe] && alone.silence == nil)
    }

    /// A swipe on the window with one touch, still active, and the page under the finger.
    private static func stuckSwipe() -> (UIWindow, UIView, PanProbe) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let page = UIView(), swipe = PanProbe()
        window.addSubview(page)
        window.addGestureRecognizer(swipe)
        swipe.fake = .changed
        swipe.touches = 1
        return (window, page, swipe)
    }

    @discardableResult
    private static func send(_ touches: Set<UITouch>, to window: UIWindow, _ known: inout WindowTouches) -> (isDown: Bool, begins: Bool) {
        let event = Fingers(touches, at: 60)
        let told = known.follow(event, in: window)
        if told.begins { StaleTouches.touchesBegan(in: event, of: window, known: known) }
        return told
    }

    /// The window's touches after a finger came down on `page` and iOS lost it: no end, and the next
    /// event tells of others only.
    private static func touchesWithALostFinger(on page: UIView, in window: UIWindow) -> WindowTouches {
        var known = WindowTouches()
        _ = known.follow(Fingers([Finger(.began, on: page)], at: 1), in: window)
        let next = Finger(.began, on: page)
        _ = known.follow(Fingers([next], at: 2), in: window)
        next.fakePhase = .ended
        _ = known.follow(Fingers([next], at: 3), in: window)
        return known
    }

    /// Only a finger that comes down alone frees a gesture, and only a swipe, scroll or pinch that is
    /// active with a touch.
    @Test func theNextFingerFreesOnlyWhatNoneIsBehind() {
        let (window, page, swipe) = Self.stuckSwipe()
        let lost = Self.touchesWithALostFinger(on: page, in: window)
        let other = Probe()
        other.fake = .changed
        other.touches = 1
        page.addGestureRecognizer(other)
        for phase: UITouch.Phase in [.stationary, .moved, .ended, .cancelled] {
            for time: TimeInterval in [30, 59] {
                var known = lost
                Self.send([Finger(.began, on: page), Finger(phase, on: page, at: time)], to: window, &known)
                #expect(swipe.switches.isEmpty, "an older finger: \(phase.rawValue) at \(time)")
            }
        }
        var known = lost
        swipe.touches = 0
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(swipe.switches.isEmpty, "a trackpad's own")
        swipe.touches = 1
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(swipe.switches == [false, true])
        #expect(other.switches.isEmpty, "another kind")
        // UIKit may keep it cancelled, with its touch, until the next one ends: not reset again.
        swipe.fake = .cancelled
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(swipe.switches == [false, true])
    }

    /// Quick scrolls one after the other: each lift was heard, so a scroll UIKit has not ended yet as
    /// the next finger comes down keeps its glide, with the same touch object or a new one.
    @Test(arguments: [true, false]) func aScrollWhoseLiftWasHeardIsNeverReset(sameTouch: Bool) {
        let (window, page, scroll) = Self.stuckSwipe()
        var known = WindowTouches()
        var finger = Finger(.began, on: page)
        for _ in 1 ... 5 {
            finger.fakePhase = .began
            var told = Self.send([finger], to: window, &known)
            #expect(told.isDown && told.begins)
            finger.fakePhase = .moved
            told = Self.send([finger], to: window, &known)
            #expect(told.isDown && !told.begins)
            finger.fakePhase = .ended
            told = Self.send([finger], to: window, &known)
            #expect(!told.isDown && !told.begins)
            if !sameTouch { finger = Finger(.began, on: page) }
        }
        #expect(!known.hasLostFinger)
        #expect(scroll.switches.isEmpty, "still active, with its touch, at every new finger")
        // The next one's end never comes: the finger after it frees the scroll.
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(scroll.switches.isEmpty)
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(scroll.switches == [false, true])
    }

    /// A pointer or a Pencil may come in events of its own, so a finger that seems alone may not be:
    /// nothing is freed while one is down, nor by one, nor while a trackpad scrolls.
    @Test(arguments: [UITouch.TouchType.pencil, .indirectPointer])
    func nothingIsFreedWithAPointerOrAPencilAbout(kind: UITouch.TouchType) {
        let (window, page, swipe) = Self.stuckSwipe()
        var known = Self.touchesWithALostFinger(on: page, in: window)
        let held = Finger(.began, on: page, kind: kind)
        Self.send([held], to: window, &known)
        #expect(swipe.switches.isEmpty, "it frees nothing itself")
        #expect(known.hasOthers)
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(swipe.switches.isEmpty, "a finger while it is down, in an event of its own")
        held.fakePhase = .ended
        Self.send([held], to: window, &known)
        #expect(!known.hasOthers)
        let scroll = PanProbe(), beside = UIView()
        window.addSubview(beside)
        beside.addGestureRecognizer(scroll)
        scroll.fake = .changed
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(swipe.switches.isEmpty, "a trackpad scrolls beside it")
        scroll.fake = .possible
        Self.send([Finger(.began, on: page)], to: window, &known)
        #expect(swipe.switches == [false, true], "nothing else about")
    }

    /// A finger still down is not lost to an event that has only a Pencil's touches.
    @Test func aPencilsOwnEventLosesNoFinger() {
        let (window, page, _) = Self.stuckSwipe()
        var known = WindowTouches()
        let finger = Finger(.began, on: page), pencil = Finger(.began, on: page, kind: .pencil)
        Self.send([finger], to: window, &known)
        Self.send([pencil], to: window, &known)
        finger.fakePhase = .ended
        Self.send([finger], to: window, &known)
        #expect(!known.hasLostFinger)
        #expect(known.hasOthers)
    }

    /// A Pencil whose end never came holds the reset back, also when UIKit hands its touch object to a
    /// later one that does end, until Plain is left.
    @Test func aLostPencilHoldsTheResetBackUntilPlainIsLeft() {
        let window = BrowserWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        let page = UIView(), swipe = PanProbe()
        window.addSubview(page)
        window.addGestureRecognizer(swipe)
        func down(_ touch: Finger) {
            touch.fakePhase = .began
            window.noteTouches(Fingers([touch], at: 60))
        }
        let pencil = Finger(.began, on: page, kind: .pencil)
        down(pencil)
        down(pencil)
        pencil.fakePhase = .ended
        window.noteTouches(Fingers([pencil], at: 60))
        swipe.fake = .changed
        swipe.touches = 1
        down(Finger(.began, on: page))
        down(Finger(.began, on: page))
        #expect(swipe.switches.isEmpty, "the lost Pencil's touch may be the one it holds")
        StaleTouches.drop(in: window)
        #expect(swipe.switches == [false, true])
        down(Finger(.began, on: page))
        #expect(swipe.switches == [false, true], "no finger lost since")
        down(Finger(.began, on: page))
        #expect(swipe.switches == [false, true, false, true], "the Pencil is forgotten: the next finger frees it")
    }

    private final class PanProbe: UIPanGestureRecognizer {
        var fake: UIGestureRecognizer.State = .possible
        var switches: [Bool] = []
        var touches = 0
        override var numberOfTouches: Int { touches }
        override var state: UIGestureRecognizer.State { get { fake } set { fake = newValue } }
        override var isEnabled: Bool { didSet { switches.append(isEnabled) } }
    }

    private final class Finger: UITouch {
        var fakePhase: UITouch.Phase
        private let kind: UITouch.TouchType
        private let fakeView: UIView
        private let time: TimeInterval
        init(_ phase: UITouch.Phase, on view: UIView, at time: TimeInterval = 60, kind: UITouch.TouchType = .direct) {
            fakePhase = phase
            self.kind = kind
            fakeView = view
            self.time = time
            super.init()
        }
        override var phase: UITouch.Phase { fakePhase }
        override var type: UITouch.TouchType { kind }
        override var view: UIView? { fakeView }
        override var window: UIWindow? { fakeView.window }
        override var timestamp: TimeInterval { time }
    }

    private final class Fingers: UIEvent {
        private let fakeTouches: Set<UITouch>
        private let time: TimeInterval
        init(_ touches: Set<UITouch>, at time: TimeInterval) {
            fakeTouches = touches
            self.time = time
            super.init()
        }
        override var allTouches: Set<UITouch>? { fakeTouches }
        override var timestamp: TimeInterval { time }
    }

    private final class HoverProbe: UIHoverGestureRecognizer {
        var switched: (Bool) -> Void = { _ in }
        override var state: UIGestureRecognizer.State { get { .changed } set {} }
        override var isEnabled: Bool { didSet { switched(isEnabled) } }
    }

    private final class Probe: UIGestureRecognizer {
        var fake: UIGestureRecognizer.State = .possible
        var switches: [Bool] = []
        var touches = 0
        override var numberOfTouches: Int { touches }
        override var state: UIGestureRecognizer.State { get { fake } set { fake = newValue } }
        override var isEnabled: Bool { didSet { switches.append(isEnabled) } }
    }
}
#endif
