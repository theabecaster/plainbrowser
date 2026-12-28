import CoreGraphics
import Foundation

/// The bottom bar's motion, judged frame by frame from what the app's probe notes on every display
/// frame (`ChromeProbe`): the bar motion UI test (`PlainUITests/BarScrollMotionTests`) runs it on
/// the frames of live gestures, and a PlainKit package test (`BarMotionCheckTests`, macOS, no
/// simulator) on frames recorded under load. One source, compiled by both, so the two never
/// judge differently. Pure: no UIKit, no XCTest.
struct BarMotionCheck {
    struct Sample {
        let time: Double, offset: Double, tracking: Bool, progress: Double
        let drawn: CGRect, model: CGRect
        let barTop: Double, barAlpha: Double, animations: Int, inset: Double, keys: String
        let host: CGRect, hostAlpha: Double, wideHost: CGRect, wideHostAlpha: Double
        let hostText: String, wideHostText: String
        /// The search sheet's morph scales the pill in this frame (the field opening or closing).
        let morphing: Bool
        /// Every place the bar set for the glass since the last sample (the probe's set-events):
        /// what a commit between two samples can draw.
        var sets: [CGRect] = []
    }

    /// What a gesture's frames show, judged frame by frame (the live test's `check`, and the
    /// recorded stalls' replay): the frames that fail, and the gesture's numbers.
    struct Judgement {
        var steps: [String] = []
        /// `unsampled`: frames drawn on a place the bar set between two samples, never sampled as
        /// a model (a stall's commit); `lateSteps`: steps passed by the span rule after a missed tick.
        var unsampled = 0, lateSteps = 0, pops = 0
        var largest = 0.0, largestTracking = 0.0, largestFinger = 0.0
    }

    /// Every frame-by-frame rule over a gesture's frames, its own two mutations included.
    func judge(_ frames: [Sample]) -> Judgement {
        // Drawn as set, every frame (`drawnAsSet`), and the check itself, twice: the same frames
        // with the bar drawn a frame later than the check allows fail it wherever the bar moved,
        // and the same frames with a missed tick made and the bar drawn 2 pt off every place it
        // set fail it there, so neither a bar that lags nor one drawn off its own places passes
        // after a missed tick.
        let tick = Self.tick(frames)
        let (drawnSteps, unsampledFrames, _) = drawnAsSet(frames, tick: tick)
        var lateFrames: Set<Int> = []
        var steps = drawnSteps
        if Self.moves(frames) {
            let (laggedSteps, _, _) = drawnAsSet(Self.laggingAFrame(frames), tick: tick)
            if laggedSteps.isEmpty { steps.append("the check passed the bar drawn a frame late") }
        }
        let (offCurve, mutated) = Self.offCurveInAGap(frames, tick: tick)
        if !mutated.isEmpty {
            let (_, _, failing) = drawnAsSet(offCurve, tick: tick)
            let passed = mutated.filter { !failing.contains($0) }
            if !passed.isEmpty { steps.append("the check passed the bar drawn 2 pt off its places after a missed tick (frames \(passed))") }
        }
        var largest = 0.0, largestTracking = 0.0, largestFinger = 0.0
        var pops = 0
        for (index, s) in frames.enumerated() {
            if s.animations > 0 { steps.append("frame \(index): animation on the bar (\(s.keys))") }
            guard index > 0 else { continue }
            let last = frames[index - 1]
            let step = Self.distance(s.drawn, last.drawn)
            largest = max(largest, step)
            // A frame's step: under the finger at most the finger's step times the bar's fastest
            // edge's travel per point of scroll, and 2 pt. The small pill's widening is the
            // fastest: about 2.9 pt a point at its peak on the iPhone 17 (90 pt over two thirds of
            // the 56 pt collapse, eased); 3.5 leaves room for the pill's drop and the rounding.
            // What is drawn is set a frame earlier (the probe notes the frame being set and the
            // one on screen): a step may carry the finger's or the progress's last step too.
            let before = index > 1 ? frames[index - 2] : last
            let finger = max(abs(s.offset - last.offset), abs(last.offset - before.offset))
            let moved = max(abs(s.progress - last.progress), abs(last.progress - before.progress))
            // A reveal from the hidden bar springs while the finger is still down: the progress
            // then moves faster than the finger can move it (1 per `chromeCollapseDistance`).
            let underFinger = s.tracking && last.tracking && moved <= finger / 56 + 0.01
            if underFinger {
                largestTracking = max(largestTracking, step)
                largestFinger = max(largestFinger, finger)
            }
            // In a spring (snap, hide, reveal) the bar is placed from the progress alone: at most
            // its fastest edge's travel per unit of progress (the widening's right edge, under
            // 220 pt) times the progress's step. A freeze and a jump fail "drawn as set" above.
            var allowed = underFinger ? finger * 3.5 + 2 : moved * 220 + 2
            // After a missed tick the drawn step covers every tick since the frame before last
            // (the drawn rect is a frame behind, and a commit held up by the stall can carry a
            // model the probe never sampled): the same rule over that span, its finger's or its
            // progress's travel across the span and the 2 pt once per tick elapsed, counted from
            // the samples' times. A frame on time keeps the rule above. So a catch-up after a
            // stall passes: the frame after the stall draws the bar's true travel over the
            // stall's span in one step. That is what a stalled main thread shows on screen, not a
            // fault of the bar, and it is intended (the lead's ruling of 2026-12-11). It is bounded
            // by the span's own progress and by the cap below (a tenth of the frames), and a step
            // past the span fails (`aCatchUpPastTheSpanFails`).
            if index > 1, s.time - last.time > 1.5 * tick || last.time - before.time > 1.5 * tick {
                let ticks = max(1, (s.time - before.time) / tick - 1)
                let fingerSpan = max(finger, abs(s.offset - before.offset))
                let movedSpan = max(moved, abs(s.progress - before.progress))
                let spanUnderFinger = s.tracking && last.tracking && movedSpan <= fingerSpan / 56 + 0.01
                let spanAllowed = spanUnderFinger ? fingerSpan * 3.5 + 2 * ticks : movedSpan * 220 + 2 * ticks
                if step > allowed, step <= spanAllowed { lateFrames.insert(index) }
                allowed = max(allowed, spanAllowed)
            }
            if step > allowed {
                steps.append(String(format: "frame %d: stepped %.1f pt (finger %.1f, allowed %.1f)", index, step, finger, allowed))
            }
            // The host's text: never another text in one frame while it shows, never a jump of
            // its drawn width or place a frame (a refit at the small pill was one).
            func visible(_ alpha: Double) -> Bool { alpha > 0.05 }
            let textPop = (s.hostText != last.hostText && visible(s.hostAlpha) && visible(last.hostAlpha))
                || (s.wideHostText != last.wideHostText && visible(s.wideHostAlpha) && visible(last.wideHostAlpha))
            let glassStep = abs(s.drawn.width - last.drawn.width) + abs(s.drawn.midX - last.drawn.midX)
            // The pill's scale (0.75 at the small pill) shrinks the host with it: compared at the
            // drawn pill's height, its width and its end from the pill's centre.
            let hostStep: Double = {
                guard s.drawn.height > 0, last.drawn.height > 0 else { return 0 }
                let h = s.drawn.height, lh = last.drawn.height
                return (abs(s.host.width / h - last.host.width / lh)
                    + abs((s.host.maxX - s.drawn.midX) / h - (last.host.maxX - last.drawn.midX) / lh)) * h
            }()
            let sizePop = visible(s.hostAlpha) && visible(last.hostAlpha) && s.wideHostAlpha == 0 && last.wideHostAlpha == 0
                && hostStep > max(3, glassStep * 1.5 + 2) && abs(s.progress - last.progress) < 0.2
            if textPop || sizePop {
                pops += 1
                steps.append(String(format: "frame %d: the host popped ('%@' %.1f wide to '%@' %.1f wide)", index,
                                    last.hostText, last.host.width, s.hostText, s.host.width))
            }
        }
        // While the finger moves down the page and the bar is between expanded and the pill, the
        // drawn width goes one way (it never narrows to widen again).
        var direction = 0.0
        for index in frames.indices.dropFirst() {
            let s = frames[index], last = frames[index - 1]
            guard s.tracking, last.tracking, s.offset > last.offset, s.progress > last.progress, s.progress <= 1 else { continue }
            // Under a point is the drawn frame's pixel rounding while the pill holds its width.
            let change = s.drawn.width - last.drawn.width
            guard abs(change) > 1 else { continue }
            if direction == 0 { direction = change } else if direction * change < 0 {
                steps.append(String(format: "frame %d: the pill's width turned (%.1f to %.1f)", index, last.drawn.width, s.drawn.width))
            }
        }
        // The span rule after a missed tick, on more than a tenth of the frames, fails: a bar
        // that skips is never hidden as missed ticks.
        if lateFrames.count * 10 > frames.count {
            steps.append("\(lateFrames.count) of \(frames.count) frames passed by an allowance after a missed tick: more than a tenth")
        }
        let lateSteps = lateFrames.count
        return Judgement(steps: steps, unsampled: unsampledFrames.count, lateSteps: lateSteps, pops: pops,
                         largest: largest, largestTracking: largestTracking, largestFinger: largestFinger)
    }

    /// The frames not drawn as set (`drawnAsSet`): what the live test's reveal checks read for
    /// the reveal's frame and the one after, with the frame before them first. Takes the
    /// recording's `tick` from the caller: a short window spanning a main-thread hold would
    /// inflate its own median tick and hide the missed tick.
    func failingFrames(_ frames: [Sample], tick: Double) -> Set<Int> {
        drawnAsSet(frames, tick: tick).failing
    }

    /// Whether the glass drawn after a one-step reveal is shown on screen: not still hidden below
    /// its resting place (the hidden bar sinks under the screen's edge, and the morph only lifts
    /// the glass toward the field), and inside the screen with 1.5 pt slack on every edge (so a
    /// glass drawn off screen above the window fails too). The glass's own opacity is not judged
    /// here: the probe's `barAlpha` is the button bar's, which the search sheet's morph fades out
    /// by design right after the reveal.
    static func shownAfterReveal(_ drawn: CGRect, resting: CGRect, screen: CGRect) -> Bool {
        !drawn.isEmpty
            && drawn.minY <= resting.minY + 1.5
            && drawn.minX >= screen.minX - 1.5 && drawn.maxX <= screen.maxX + 1.5
            && drawn.minY >= screen.minY - 1.5 && drawn.maxY <= screen.maxY + 1.5
    }

    /// Whether `drawn` is on the straight way from the resting glass to `end`, every edge within
    /// 1.5 pt of the one place its height names. The search sheet's opening plays in the render
    /// server since 2026-12-23: the glass is set once, at the field, and the places on its way are
    /// drawn without the main thread ever setting them, so no set-event names them.
    static func isOnTheWay(_ drawn: CGRect, from resting: CGRect, to end: CGRect) -> Bool {
        let travel = end.minY - resting.minY
        guard abs(travel) > 1.5 else { return false }
        let part = (drawn.minY - resting.minY) / travel
        guard part >= 0, part <= 1 else { return false }
        func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * part }
        let place = CGRect(x: between(resting.minX, end.minX), y: drawn.minY,
                           width: between(resting.width, end.width), height: between(resting.height, end.height))
        return distance(drawn, place) <= 1.5
    }

    /// What one try of a one-step reveal shows (`judgeReveal`): any failures seen in what was
    /// recorded, and why the caller should try again when evidence is missing (`nil` when the
    /// evidence is complete).
    struct RevealVerdict {
        var failures: [String] = []
        var retry: String?
    }

    /// One try of a one-step reveal (the frame before, the reveal's frame, and the frame after),
    /// judged in order: what was recorded first (a failure seen once fails the test, whatever
    /// later tries show; only missing evidence is retried), then the resting-model check when the
    /// reveal frame is on time or not morphing, and a retry reason when evidence is missing.
    static func judgeReveal(before: Sample?, reveal: Sample, next: Sample?, resting: CGRect, screen: CGRect, tick: Double) -> RevealVerdict {
        // Judge what was recorded on this try before deciding to retry: a failure seen once
        // fails the test, whatever later tries show; only missing evidence is retried. Drawn
        // as set, on screen, by the gesture's own rule (`BarMotionCheck.failingFrames`: a
        // place the bar set lately, the probe's set-events included, in the order set).
        func drawn(_ s: Sample) -> String {
            String(format: "drawn %.1f,%.1f %.1fx%.1f, set %.1f,%.1f %.1fx%.1f", s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                   s.model.minX, s.model.minY, s.model.width, s.model.height)
        }
        var failures: [String] = []
        // The frame before the reveal's (the hidden bar's), the reveal's, and the one after.
        let window = [before, reveal, next].compactMap { $0 }
        let failing = BarMotionCheck().failingFrames(window, tick: tick)
        let revealIndex = before == nil ? 0 : 1
        // After a missed tick the first frame seen can be one of the opening's own, on its way to
        // the field: the reveal's frame was not seen, which is missing evidence (the retry below),
        // not a wrong frame.
        let gap = before.map { reveal.time - $0.time } ?? 0
        let isMissed = reveal.morphing && gap > 1.5 * tick
        let isOpening = isMissed && reveal.animations > 0 && isOnTheWay(reveal.drawn, from: resting, to: reveal.model)
        if failing.contains(revealIndex), !isOpening {
            failures.append("one-step reveal, the reveal's frame: \(drawn(reveal))")
        }
        // The frame after draws as set too. Opening the field holds the main thread (80 to 293
        // ms in 8 runs of 8), so the frame after is late, and the search sheet's morph has moved
        // the glass by then: a morph place set in the hold is among the probe's set-events, so
        // it is read, not guessed. Once the render server plays the opening (`morphing`, its
        // animations on the glass), the glass is on its way to the one place set, the field
        // (`isOnTheWay`). A glass still drawn hidden (below its resting place) or off
        // screen fails. What the screen shows inside that hold is not seen: the probe runs on
        // the main thread. So a glass kept hidden through the hold and shown just before the
        // next sample passes, and that is intended (the lead's ruling of 2026-12-11). The test
        // proves three things: the reveal's frame sets the glass at rest, it draws as set, and
        // the first frame after the hold draws the glass shown on screen (not hidden or off
        // screen). A time bound would flake (the hold reached 293 ms); the hold itself is a
        // perf item, not this test's.
        if let next {
            let nextAsSet = !failing.contains(revealIndex + 1)
                || (next.morphing && next.animations > 0 && isOnTheWay(next.drawn, from: resting, to: next.model))
            // Hidden is below the resting glass, and the morph only lifts the glass toward the
            // field inside the window (`BarMotionCheck.shownAfterReveal`): a glass drawn lower
            // than its rest (by more than 1.5 pt) is still hidden, and one outside the window
            // is off screen.
            let shown = shownAfterReveal(next.drawn, resting: resting, screen: screen)
            let stillHidden = next.drawn.minY > resting.minY + 1.5
            let offScreen = !shown && !stillHidden
            let reason = stillHidden ? " (still hidden)" : (offScreen ? " (off screen)" : "")
            if !(nextAsSet && shown) {
                failures.append("one-step reveal, the frame after: \(drawn(next))\(reason)")
            }
        }
        // The glass back at its resting place and size in the frame the bar is back, before
        // the search sheet's morph scales the pill toward the field: every edge within a point
        // of the resting glass. The morph may begin in that same frame (its first scale is
        // still 1: under load, 3 runs of 5 sampled it so), so the frame is judged by the glass
        // it set, not by whether the morph has begun. When the reveal's frame came after a
        // missed tick and is already morphing, that resting-model evidence is missing: retry.
        if isMissed {
            return RevealVerdict(failures: failures, retry: "the reveal's frame was not sampled")
        }
        let m = reveal.model
        if distance(m, resting) > 1 {
            failures.append(String(format: "one-step reveal: the glass at rest (set %.1f,%.1f %.1fx%.1f, rests %.1f,%.1f %.1fx%.1f)",
                                          m.minX, m.minY, m.width, m.height, resting.minX, resting.minY, resting.width, resting.height))
        }
        guard next != nil else {
            return RevealVerdict(failures: failures, retry: "no frame after the reveal's")
        }
        return RevealVerdict(failures: failures, retry: nil)
    }

    /// Drawn as set: each frame's drawn glass is within 1.5 pt of a place the bar set for it
    /// lately: this frame's model or the last frame's (the model may move after the frame's sample,
    /// before its commit), or any place the probe saw the bar set since the sample before last
    /// (`Sample.sets`). Around a missed tick a commit can carry a place set between two samples
    /// (touches held up by the stall arrive together): the probe noted it as set, so it is read,
    /// not guessed. A place set longer ago (a stale model replayed, a frame of lag) is in none of
    /// these and fails. And in the order set: among matching places at or after the one the frame
    /// before drew, if any is within 0.5 pt of the drawn glass (a screen's pixel rounding), a frame
    /// is assigned the earliest of those; otherwise it is assigned the nearest one, ties to the
    /// earliest index. Both halves earn their place: taking the earliest within pixel rounding
    /// keeps a real turn back through an earlier position (such as sets `[10.12, 20, 10]` drawn as
    /// `[10, 20, 10]`) from assigning the first `10` to the final `10` and failing the `20` as out
    /// of order; taking the nearest beyond rounding keeps a drawn glass from being assigned to an
    /// earlier set within the 1.5 pt tolerance, which let a stale replay pass in round 9. If every
    /// match was set before the one the frame before drew it fails (a place already replaced on
    /// screen, drawn again, is a stutter). And when a frame is assigned the same place index as the
    /// frame before, its drawn glass must be within 0.5 pt of the frame before's drawn glass: one
    /// place is one commit, and a commit draws the same pixels each frame, so two drawings more
    /// than pixel rounding apart cannot both be that place and one tolerance cannot be spent twice.
    /// If it is more than 0.5 pt away, a drawing that cannot be the frame before's commit must be a
    /// later one, so the frame picks again by the same rule among matching places strictly after
    /// that index, and fails only when no later place fits.
    /// And no held frame while moving: the screen shows the newest commit
    /// each frame; a place already on screen shown again while the bar moved is a dropped frame,
    /// then the next frame jumps two steps. Held is geometric, not by set index: a repeated or near
    /// set must neither hide a hold nor make a moving glass look held. A held frame shows the same
    /// commit, so its drawn rect is the same to the pixel; a real one-pixel step on a 3x screen is
    /// 0.33 pt. So a drawn glass within 0.1 pt (below a 3x pixel) of the frame before's drawn glass
    /// fails when the model moved more than 1.5 pt on this frame and on the one before it (the
    /// first frame after rest legitimately still shows the resting commit a frame behind) and no
    /// tick was missed (at most 1.5 ticks, using the caller's `tick`); a frame on the same place
    /// while the model did not move (rest, a hold of the finger) still passes. A sample's model is
    /// the last place set before it. Returns the frames that fail (described, and their indices),
    /// and the frames drawn on a set place no sample showed as a model.
    private func drawnAsSet(_ frames: [Sample], tick: Double) -> (steps: [String], unsampled: Set<Int>, failing: Set<Int>) {
        var steps: [String] = [], unsampled: Set<Int> = [], failing: Set<Int> = []
        // Every place set, in order; `ends[i]`: how many were set up to sample `i`.
        var places: [CGRect] = [], ends: [Int] = []
        for s in frames {
            places += s.sets
            ends.append(places.count)
        }
        func pick(from pool: [(place: Int, distance: CGFloat)]) -> Int? {
            (pool.filter { $0.distance <= 0.5 }.min(by: { $0.place < $1.place })
                ?? pool.min(by: { $0.distance != $1.distance ? $0.distance < $1.distance : $0.place < $1.place }))?.place
        }
        var lastDrawn = -1
        var lastDrawnRect: CGRect?
        for (index, s) in frames.enumerated() {
            let previous = index > 0 ? frames[index - 1] : s
            let from = index > 1 ? ends[index - 2] : 0
            var candidates: [(place: Int, distance: CGFloat)] = (from..<ends[index]).compactMap { i -> (place: Int, distance: CGFloat)? in
                let d = Self.distance(s.drawn, places[i])
                return d <= 1.5 ? (place: i, distance: d) : nil
            }
            let modelDistance = Self.distance(s.drawn, s.model)
            let previousModelDistance = Self.distance(s.drawn, previous.model)
            let onModel = modelDistance <= 1.5
            let onPreviousModel = previousModelDistance <= 1.5
            if onModel { candidates.append((place: ends[index] - 1, distance: modelDistance)) }
            if onPreviousModel { candidates.append((place: index > 0 ? ends[index - 1] - 1 : ends[index] - 1, distance: previousModelDistance)) }
            let describe = String(format: "drawn %.1f,%.1f %.1fx%.1f, set %.1f,%.1f %.1fx%.1f",
                                  s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                                  s.model.minX, s.model.minY, s.model.width, s.model.height)
            if candidates.isEmpty {
                failing.insert(index)
                steps.append("frame \(index): \(describe)")
                continue
            }
            let inOrder = candidates.filter { $0.place >= lastDrawn }
            guard var place = pick(from: inOrder) else {
                failing.insert(index)
                steps.append("frame \(index): \(describe), a place set before the one the frame before drew")
                continue
            }
            // Only real set places (`>= 0`): `-1` is the placeholder before any set-event exists.
            // A drawing that cannot be the frame before's commit must be a later one, if a later
            // place fits.
            if place >= 0, place == lastDrawn, let lastDrawnRect, Self.distance(s.drawn, lastDrawnRect) > 0.5 {
                if let later = pick(from: inOrder.filter { $0.place > lastDrawn }) {
                    place = later
                } else {
                    failing.insert(index)
                    steps.append("frame \(index): \(describe), drawn off the place the frame before drew (one commit draws the same pixels)")
                    continue
                }
            }
            if index > 1,
               Self.distance(s.drawn, previous.drawn) <= 0.1,
               Self.distance(s.model, previous.model) > 1.5,
               Self.distance(previous.model, frames[index - 2].model) > 1.5,
               s.time - previous.time <= 1.5 * tick {
                failing.insert(index)
                steps.append("frame \(index): \(describe), held a frame: the same place drawn again while the bar moved")
                continue
            }
            lastDrawn = place
            lastDrawnRect = s.drawn
            if !onModel && !onPreviousModel { unsampled.insert(index) }
        }
        return (steps, unsampled, failing)
    }

    /// The probe's tick: the median time between two samples.
    static func tick(_ frames: [Sample]) -> Double {
        let gaps = zip(frames.dropFirst(), frames).map { $0.time - $1.time }.filter { $0 > 0 }.sorted()
        return gaps.isEmpty ? 1.0 / 60 : gaps[gaps.count / 2]
    }

    /// The frames with a missed tick made and the bar drawn off its places in it (the check's own
    /// test): at up to three frames where the bar moved more than 3 pt (the first, the middle and
    /// the last such), the frame's sample is made two ticks late and its glass drawn at the middle
    /// of the last frame's model and this one's, grown by 2 pt on every edge. A grown glass is
    /// none of the places the bar set (the collapse never grows the glass's width and height
    /// together, and the hide moves it at one size). Returns the frames and the mutated indices.
    private static func offCurveInAGap(_ frames: [Sample], tick: Double) -> (frames: [Sample], mutated: [Int]) {
        func edge(_ a: CGRect, _ b: CGRect) -> CGFloat {
            max(abs(a.minX - b.minX), abs(a.maxX - b.maxX), abs(a.minY - b.minY), abs(a.maxY - b.maxY))
        }
        let moving = frames.indices.dropFirst(2).filter { edge(frames[$0].model, frames[$0 - 1].model) > 3 }
        guard let first = moving.first, let last = moving.last else { return (frames, []) }
        let mutated = Array(Set([first, moving[moving.count / 2], last])).sorted()
        var delay = 0.0
        let result = frames.enumerated().map { index, s -> Sample in
            var drawn = s.drawn
            if mutated.contains(index) {
                delay += 2 * tick
                let a = frames[index - 1].model, b = s.model
                drawn = CGRect(x: (a.minX + b.minX) / 2, y: (a.minY + b.minY) / 2,
                               width: (a.width + b.width) / 2, height: (a.height + b.height) / 2).insetBy(dx: -2, dy: -2)
            }
            return Sample(time: s.time + delay, offset: s.offset, tracking: s.tracking, progress: s.progress, drawn: drawn, model: s.model,
                          barTop: s.barTop, barAlpha: s.barAlpha, animations: s.animations, inset: s.inset, keys: s.keys,
                          host: s.host, hostAlpha: s.hostAlpha, wideHost: s.wideHost, wideHostAlpha: s.wideHostAlpha,
                          hostText: s.hostText, wideHostText: s.wideHostText, morphing: s.morphing, sets: s.sets)
        }
        return (result, mutated)
    }

    /// The frames with the bar drawn a frame later than the check allows (the check's own test):
    /// each frame drawing the model of two frames before. A bar drawn a frame behind its model is
    /// what every commit does (the probe samples before it), so the mutation is one frame past it.
    private static func laggingAFrame(_ frames: [Sample]) -> [Sample] {
        frames.enumerated().map { index, s in
            let drawn = index > 1 ? frames[index - 2].model : s.drawn
            return Sample(time: s.time, offset: s.offset, tracking: s.tracking, progress: s.progress, drawn: drawn, model: s.model,
                          barTop: s.barTop, barAlpha: s.barAlpha, animations: s.animations, inset: s.inset, keys: s.keys,
                          host: s.host, hostAlpha: s.hostAlpha, wideHost: s.wideHost, wideHostAlpha: s.wideHostAlpha,
                          hostText: s.hostText, wideHostText: s.wideHostText, morphing: s.morphing, sets: s.sets)
        }
    }

    /// Whether the bar's model moved more than 3 pt a frame for three frames running: a frame's lag
    /// then shows (a bar barely moving, drawn a frame late, is still where it was set).
    private static func moves(_ frames: [Sample]) -> Bool {
        var run = 0
        for (index, s) in frames.enumerated().dropFirst() {
            let step = max(abs(s.model.minX - frames[index - 1].model.minX), abs(s.model.maxX - frames[index - 1].model.maxX),
                           abs(s.model.minY - frames[index - 1].model.minY), abs(s.model.maxY - frames[index - 1].model.maxY))
            run = step > 3 ? run + 1 : 0
            if run >= 3 { return true }
        }
        return false
    }

    /// The largest move of any edge between two rects.
    static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.maxX - b.maxX), abs(a.minY - b.minY), abs(a.maxY - b.maxY))
    }

    /// A frame as one line of text: what the live test attaches for reading a failure, and what
    /// `sample(fromReport:)` reads back (the recorded stalls are such lines).
    static func report(_ s: Sample) -> String {
        String(format: "%.4f off %.2f trk %d p %.4f drawn %.2f %.2f %.2f %.2f model %.2f %.2f %.2f %.2f bar %.2f/%.2f anim %d %@ inset %.2f host %.2f %.2f %.2f wide %.2f %.2f %.2f '%@' '%@' morph %d%@",
               s.time, s.offset, s.tracking ? 1 : 0, s.progress, s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
               s.model.minX, s.model.minY, s.model.width, s.model.height, s.barTop, s.barAlpha, s.animations, s.keys, s.inset,
               s.host.minX, s.host.width, s.hostAlpha, s.wideHost.minX, s.wideHost.width, s.wideHostAlpha, s.hostText, s.wideHostText,
               s.morphing ? 1 : 0, Self.setsText(s.sets))
    }

    /// The sets as `report` writes them: " sets <count> x y w h …", or nothing without any.
    private static func setsText(_ sets: [CGRect]) -> String {
        guard !sets.isEmpty else { return "" }
        let values = sets.flatMap { [$0.minX, $0.minY, $0.width, $0.height] }.map { String(format: "%.2f", $0) }
        return " sets \(sets.count) " + values.joined(separator: " ")
    }

    /// A frame as `report` writes it, or nil.
    static func sample(fromReport line: String) -> Sample? {
        guard let quote = line.firstIndex(of: "'") else { return nil }
        let words = line[..<quote].split(separator: " ").map(String.init)
        func after(_ key: String, _ count: Int = 1) -> [Double]? {
            guard let at = words.firstIndex(of: key), at + count < words.count else { return nil }
            let values = words[(at + 1)...(at + count)].compactMap { Double($0) }
            return values.count == count ? values : nil
        }
        let quoted = line[quote...].split(separator: "'", omittingEmptySubsequences: false).map(String.init)
        guard let time = Double(words.first ?? ""), let offset = after("off"), let tracking = after("trk"), let progress = after("p"),
              let drawn = after("drawn", 4), let model = after("model", 4), let anim = after("anim"), let inset = after("inset"),
              let host = after("host", 3), let wide = after("wide", 3),
              let barAt = words.firstIndex(of: "bar"), barAt + 1 < words.count, quoted.count >= 5 else { return nil }
        let bar = words[barAt + 1].split(separator: "/").compactMap { Double($0) }
        guard bar.count == 2, let animAt = words.firstIndex(of: "anim"), let insetAt = words.firstIndex(of: "inset") else { return nil }
        func rect(_ v: [Double]) -> CGRect { CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }
        // The host's place across only (as noted): its height is the glass's, for the pop check's ratios.
        return Sample(time: time, offset: offset[0], tracking: tracking[0] == 1, progress: progress[0], drawn: rect(drawn), model: rect(model),
                      barTop: bar[0], barAlpha: bar[1], animations: Int(anim[0]), inset: inset[0],
                      keys: words[(animAt + 2)..<insetAt].joined(separator: " "),
                      host: CGRect(x: host[0], y: 0, width: host[1], height: drawn[3]), hostAlpha: host[2],
                      wideHost: CGRect(x: wide[0], y: 0, width: wide[1], height: drawn[3]), wideHostAlpha: wide[2],
                      hostText: quoted[1], wideHostText: quoted[3], morphing: quoted[4].contains("morph 1"),
                      sets: sets(after: String(quoted[4...].joined(separator: "'"))))
    }

    /// The sets after a report's last quote (`setsText`), none when it notes none.
    private static func sets(after tail: String) -> [CGRect] {
        let words = tail.split(separator: " ").map(String.init)
        guard let at = words.firstIndex(of: "sets"), at + 1 < words.count, let count = Int(words[at + 1]) else { return [] }
        let values = words.dropFirst(at + 2).compactMap { Double($0) }
        guard values.count == count * 4 else { return [] }
        return (0..<count).map { CGRect(x: values[4 * $0], y: values[4 * $0 + 1], width: values[4 * $0 + 2], height: values[4 * $0 + 3]) }
    }
}
