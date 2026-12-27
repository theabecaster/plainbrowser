#if canImport(UIKit)
import QuartzCore
import SwiftUI
import UIKit

/// Moves one value along a spring, frame by frame, from an update link tied to the view's display
/// and asking for 80–120 Hz (docs/plan.md, frame rate budget).
///
/// For motion the user can grab mid-flight: `value` is always what is on screen (the caller applies
/// it in `onFrame`), so a gesture that starts during the motion takes over from it with no jump,
/// and a new target keeps the current velocity. Callers apply `value` with transform and alpha only.
public final class SpringDriver {
    /// Big motion asks for the display's top rate; 80 is the floor before it reads as stutter.
    public static let frameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
    /// For a motion the system's own animations run beside (the keyboard, the launch): with 80 allowed the
    /// system took the whole display down to it, 6 or 7 frames of 12.5 ms in an opening of search (test iPhone,
    /// 2026-12-27). It is asked for only while the motion runs. A 60 Hz screen runs at its own rate.
    public nonisolated static let fullFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
    /// What this driver's motion asks the display for.
    public var frameRates = SpringDriver.frameRateRange

    /// The value on screen.
    public private(set) var value: CGFloat
    /// Where the running spring ends; equal to `value` at rest.
    public private(set) var target: CGFloat
    public var isRunning: Bool { link != nil }

    /// The running spring: the one given at init, or the one the last `animate` asked for.
    private var spring: Spring
    /// When set, the spring lands on its target once the value is within this distance of it and
    /// moves less than this a frame (the motion is visibly over), instead of after the
    /// spring's long sub-point tail. The jump to the target is below what the eye can see.
    private let restDistance: CGFloat?
    private let defaultSpring: Spring
    private var link: UIUpdateLink?
    private var origin: CGFloat = 0
    private var initialVelocity: CGFloat = 0
    private var startTime: TimeInterval = 0
    private var duration: TimeInterval = 0
    private var lastTime: TimeInterval = 0
    /// The spring's clock starts at the first frame the link delivers, not at the call
    /// (`animate(fromFirstFrame:)`).
    private var awaitsFirstFrame = false
    /// The motion stands at its start until `release(after:)`.
    public private(set) var isHeld = false
    /// The running motion shows every part of itself: a frame that comes late moves the spring on
    /// by `longestStep` at most (`animate(fromFirstFrame:)`).
    private var showsWholeMotion = false
    /// The most a whole-motion spring advances in one frame: two 60 Hz frames. A stall on the main
    /// thread (the keyboard arriving or leaving) then stretches the motion a little instead of
    /// cutting to its end.
    private static let longestStep: TimeInterval = 1 / 30
    /// When the render server began what it draws of this motion (`follow`), until that is known.
    private var drawnStart: (() -> TimeInterval?)?
    #if DEBUG
    /// A single display tick of a running spring. Frame strips and tests read each tick to prove a
    /// late frame moves the spring by `longestStep` at most.
    public struct DebugTick: Sendable {
        public let time: TimeInterval
        public let springTime: TimeInterval
        public let springStep: TimeInterval
        public let value: CGFloat
        public let previousValue: CGFloat
        public let capped: Bool
        public let first: Bool
    }

    /// Frame strips (`-PlainAnimationSpeed`, Debug builds): springs run at this share of their
    /// speed, as the window's Core Animation does.
    public static var debugTimeScale: Double = 1

    /// Frame strips and tests read each tick to prove a late frame moves the spring by
    /// `longestStep` at most.
    public static var debugOnTick: (@MainActor (SpringDriver, DebugTick) -> Void)?

    private var lastElapsed: TimeInterval = 0
    #endif
    private var onFrame: ((CGFloat) -> Void)?
    private var completion: (() -> Void)?

    /// - Parameter restDistance: lands on the target, and completes, once the motion is visibly
    ///   over (see `restDistance`); nil runs the spring to its full settle.
    public init(spring: Spring, value: CGFloat = 0, restDistance: CGFloat? = nil) {
        self.spring = spring
        self.defaultSpring = spring
        self.restDistance = restDistance
        self.value = value
        self.target = value
    }

    /// The current velocity, in value units per second.
    public var velocity: CGFloat {
        guard isRunning, !isHeld else { return 0 }
        return spring.velocity(target: target - origin, initialVelocity: initialVelocity, time: springTime(at: lastTime))
    }

    /// Springs from the on-screen value to `target`. Called while running, it retargets from where
    /// the value is, keeping the current velocity unless `velocity` is given.
    ///
    /// - Parameters:
    ///   - velocity: the starting velocity in value units per second (a gesture's release).
    ///   - spring: this motion's spring, when it is not the driver's own (a calmer exit than the
    ///     snap, for example). A retarget starts from the current velocity either way.
    ///   - fromFirstFrame: the spring's time starts at the first frame after the call, so work
    ///     done in the same turn (a layout, the keyboard starting) never eats the start of the
    ///     motion, and a frame that comes late later on moves it on by two frames' time at most:
    ///     the whole motion is shown, never cut to its end.
    ///   - held: the value stands, with `onFrame` called for each frame, until `release(after:)`.
    ///   - view: the view whose display paces the frames.
    ///   - onFrame: applies a value; runs once per frame, and once with `target` at the end.
    ///   - completion: runs when the spring settles (or comes to rest, with `restDistance`), not
    ///     when it is stopped or retargeted.
    ///
    /// Under Reduce Motion, or with the view off screen, the value jumps to `target`; under Reduce
    /// Motion the caller wraps the call in `Motion.crossfade`.
    public func animate(
        to target: CGFloat, velocity: CGFloat? = nil, spring: Spring? = nil, fromFirstFrame: Bool = false,
        held: Bool = false, in view: UIView,
        onFrame: @escaping (CGFloat) -> Void, completion: (() -> Void)? = nil
    ) {
        let now = CACurrentMediaTime()
        // A whole-motion spring's clock is its own (stalls are skipped): its velocity is the last
        // frame's, not the wall clock's.
        let startVelocity = velocity ?? (showsWholeMotion ? self.velocity : self.velocity(at: now))
        self.spring = spring ?? defaultSpring
        self.onFrame = onFrame
        self.completion = completion
        guard !Motion.prefersCrossfade, view.window != nil, target != value || startVelocity != 0 else {
            finish(at: target)
            return
        }
        origin = value
        self.target = target
        initialVelocity = startVelocity
        startTime = now
        isHeld = held
        drawnStart = nil
        lastTime = startTime
        #if DEBUG
        lastElapsed = 0
        #endif
        awaitsFirstFrame = fromFirstFrame && link == nil
        showsWholeMotion = fromFirstFrame
        duration = self.spring.settlingDuration(target: target - origin, initialVelocity: startVelocity, epsilon: 0.001)
        if link == nil {
            let link = UIUpdateLink(view: view)
            link.addAction { [weak self] _, info in self?.step(to: info.modelTime) }
            link.preferredFrameRateRange = frameRates
            link.requiresContinuousUpdates = true
            link.isEnabled = true
            self.link = link
        }
    }

    /// Stops where the value is now and returns it. The completion does not run.
    @discardableResult
    public func stop() -> CGFloat {
        endLink()
        target = value
        onFrame = nil
        completion = nil
        return value
    }

    /// Ends a running spring at its target now, as if it had settled: `onFrame` gets the target
    /// and the completion runs. Nothing happens when no spring runs. For a motion the app must
    /// not leave half way (its scene leaving the screen).
    public func complete() {
        guard isRunning else { return }
        finish(at: target)
    }

    /// Sets the value without motion, stopping a running spring. Nothing is called back.
    public func jump(to value: CGFloat) {
        stop()
        self.value = value
        target = value
    }

    /// Brings `value` up to this moment, not the last frame's: for whoever takes over a motion the
    /// render server plays (`RenderedMotion`) while the main thread was held up. A spring that is
    /// over by now ends as it would on its next frame.
    public func catchUp() {
        guard isRunning, !awaitsFirstFrame, !isHeld else { return }
        step(to: max(CACurrentMediaTime(), lastTime))
    }

    /// When the running spring starts, or started, to move (media time).
    public var startsAt: TimeInterval { startTime }

    /// Lets a held motion go, `delay` from now. Called again before it moves, it sets a new start.
    public func release(after delay: TimeInterval = 0) {
        let now = CACurrentMediaTime()
        guard isRunning, isHeld || startTime > now else { return }
        isHeld = false
        drawnStart = nil
        startTime = now + delay
        lastTime = startTime
    }

    /// The render server draws this motion from `start` on, but begins it when it gets it: on a busy
    /// main thread that is some frames later. The spring's clock follows what is drawn, so a finger
    /// takes over what it sees and the end is not cut short. `drawn` says when it began: 0 while it
    /// has not, nil if nothing draws it.
    public func follow(from start: TimeInterval, drawn: @escaping () -> TimeInterval?) {
        let ahead = max(0, start - startTime)
        drawnStart = { drawn().map { $0 == 0 ? 0 : $0 - ahead } }
    }

    private func followWhatIsDrawn(at time: TimeInterval) {
        guard let drawnStart else { return }
        let begin = drawnStart()
        if begin == 0 {
            startTime = max(startTime, time)
        } else {
            self.drawnStart = nil
            if let begin { startTime = begin }
        }
    }

    /// The rest of the running spring from `start` (media time) for a UIKit animator, for a view whose
    /// inside only UIKit can animate (a glass): the same spring, from the value and speed it has then.
    /// Nil when nothing is left to move.
    public func timing(from start: TimeInterval) -> (value: CGFloat, spring: UISpringTimingParameters)? {
        guard isRunning else { return nil }
        let time = springTime(at: start)
        let value = origin + spring.value(target: target - origin, initialVelocity: initialVelocity, time: time)
        let left = target - value
        guard abs(left) > 0.001 else { return nil }
        let speed = spring.velocity(target: target - origin, initialVelocity: initialVelocity, time: time) / left
        return (value, UISpringTimingParameters(
            duration: spring.duration, bounce: spring.bounce, initialVelocity: CGVector(dx: speed, dy: speed)
        ))
    }

    /// One point of the running spring: seconds from the time asked about, and the value then.
    public struct CurvePoint: Sendable {
        public let time: TimeInterval
        public let value: CGFloat
    }

    /// The rest of the running spring from `start` (media time) to its target, for
    /// `RenderedMotion`: every 120 Hz frame while it gathers speed, where the curve bends most,
    /// fewer after, straight lines between. Empty at rest.
    public func curve(from start: TimeInterval) -> [CurvePoint] {
        guard isRunning else { return [] }
        let begin = springTime(at: start)
        guard begin < duration else { return [CurvePoint(time: 0, value: value), CurvePoint(time: Self.shortestFrame, value: target)] }
        var points: [CurvePoint] = []
        var time: TimeInterval = 0
        while begin + time < duration {
            let value = origin + spring.value(target: target - origin, initialVelocity: initialVelocity, time: begin + time)
            if let restDistance, time > 0.1, abs(target - value) <= restDistance { break }
            points.append(CurvePoint(time: time, value: value))
            time += Self.shortestFrame * (time < 0.04 ? 1 : time < 0.2 ? 2 : 4)
        }
        points.append(CurvePoint(time: time, value: target))
        return points
    }

    /// Moves the value to `value` when the frame it is measured from moved: what is drawn stays
    /// where it is, and a running motion goes on at the same speed and clock.
    public func shift(to value: CGFloat) {
        if isRunning {
            let delta = value - self.value
            origin += delta
            target += delta
            self.value = value
        } else {
            self.value = value
            target = value
        }
    }

    /// Advances a running spring by `delta` seconds without a display link, so tests can sample
    /// and settle frame-driven motion deterministically.
    @_spi(Testing) public func stepForTesting(by delta: TimeInterval) {
        guard isRunning else { return }
        step(to: lastTime + delta)
    }

    private func velocity(at time: TimeInterval) -> CGFloat {
        guard isRunning, !isHeld else { return 0 }
        return spring.velocity(target: target - origin, initialVelocity: initialVelocity, time: springTime(at: time))
    }

    /// The spring's own time at `time`: slowed with the window in frame strips.
    private func springTime(at time: TimeInterval) -> TimeInterval {
        #if DEBUG
        max(0, time - startTime) * Self.debugTimeScale
        #else
        max(0, time - startTime)
        #endif
    }

    private func step(to time: TimeInterval) {
        if isHeld {
            onFrame?(value)
            return
        }
        if awaitsFirstFrame {
            // The motion begins now: this frame shows its start.
            awaitsFirstFrame = false
            startTime = time
            lastTime = time
            #if DEBUG
            lastElapsed = 0
            let current = value
            #endif
            onFrame?(value)
            #if DEBUG
            Self.debugOnTick?(
                self,
                DebugTick(
                    time: time,
                    springTime: 0,
                    springStep: 0,
                    value: current,
                    previousValue: current,
                    capped: false,
                    first: true
                )
            )
            #endif
            return
        }
        followWhatIsDrawn(at: time)
        let previousTime = lastTime
        #if DEBUG
        let previousValue = value
        var capped = false
        #endif
        if showsWholeMotion, time - previousTime > Self.longestStep {
            // A late frame: the spring's clock skips the stall.
            startTime += time - previousTime - Self.longestStep
            #if DEBUG
            capped = true
            #endif
        }
        lastTime = max(time, startTime)
        #if DEBUG
        let springTime = lastTime - startTime
        let springStep = springTime - lastElapsed
        lastElapsed = springTime
        let elapsed = springTime * Self.debugTimeScale
        #else
        let elapsed = lastTime - startTime
        #endif
        guard elapsed < duration else {
            #if DEBUG
            finish(
                at: target,
                tick: DebugTick(
                    time: time,
                    springTime: springTime,
                    springStep: springStep,
                    value: target,
                    previousValue: previousValue,
                    capped: capped,
                    first: false
                )
            )
            #else
            finish(at: target)
            #endif
            return
        }
        let next = origin + spring.value(target: target - origin, initialVelocity: initialVelocity, time: elapsed)
        if let restDistance, elapsed > 0, abs(target - next) <= restDistance {
            // Moving less than `restDistance` a frame, from the spring's own velocity over this
            // frame's interval (at least a 120 Hz frame): a sample that repeats a time, or a start
            // near the target with a flick's velocity, never reads as rest.
            let frame = max(lastTime - previousTime, Self.shortestFrame)
            let speed = abs(spring.velocity(target: target - origin, initialVelocity: initialVelocity, time: elapsed))
            if speed * frame <= restDistance {
                #if DEBUG
                finish(
                    at: target,
                    tick: DebugTick(
                        time: time,
                        springTime: springTime,
                        springStep: springStep,
                        value: target,
                        previousValue: previousValue,
                        capped: capped,
                        first: false
                    )
                )
                #else
                finish(at: target)
                #endif
                return
            }
        }
        value = next
        onFrame?(value)
        #if DEBUG
        Self.debugOnTick?(
            self,
            DebugTick(
                time: time,
                springTime: springTime,
                springStep: springStep,
                value: next,
                previousValue: previousValue,
                capped: capped,
                first: false
            )
        )
        #endif
    }

    /// The top rate's frame (`frameRateRange`), the shortest interval a rest check assumes.
    private static let shortestFrame: TimeInterval = 1 / 120

    #if DEBUG
    private func finish(at target: CGFloat, tick: DebugTick? = nil) {
        let completion = finishFrame(at: target)
        if let tick {
            Self.debugOnTick?(self, tick)
        }
        completion?()
    }
    #else
    private func finish(at target: CGFloat) {
        let completion = finishFrame(at: target)
        completion?()
    }
    #endif

    private func finishFrame(at target: CGFloat) -> (() -> Void)? {
        endLink()
        value = target
        self.target = target
        let onFrame = self.onFrame
        let completion = self.completion
        self.onFrame = nil
        self.completion = nil
        onFrame?(target)
        return completion
    }

    private func endLink() {
        isHeld = false
        drawnStart = nil
        awaitsFirstFrame = false
        link?.isEnabled = false
        link = nil
    }
}
#endif
