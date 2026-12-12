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
    }

    /// What a gesture's frames show, judged frame by frame (the live test's `check`, and the
    /// recorded stalls' replay): the frames that fail, and the gesture's numbers.
    struct Judgement {
        var steps: [String] = []
        var relaxed = 0, lateSteps = 0, pops = 0
        var largest = 0.0, largestTracking = 0.0, largestFinger = 0.0
    }

    /// Every frame-by-frame rule over a gesture's frames, its own two mutations included; the
    /// bar's curve (`setModels`) must already hold them (`learn`).
    func judge(_ frames: [Sample]) -> Judgement {
        // Drawn as set, every frame (`drawnAsSet`), and the check itself, twice: the same frames
        // with the bar drawn a frame later than the check allows fail it wherever the bar moved,
        // and the same frames with a missed tick made and the bar drawn 2 pt off its curve in it
        // fail it there, so neither a bar that lags nor one drawn off its own path is passed by
        // the allowance after a missed tick.
        let tick = Self.tick(frames)
        let (drawnSteps, relaxedFrames, _) = drawnAsSet(frames)
        let relaxed = relaxedFrames.count
        var lateFrames: Set<Int> = []
        var steps = drawnSteps
        if Self.moves(frames) {
            let (laggedSteps, _, _) = drawnAsSet(Self.laggingAFrame(frames))
            if laggedSteps.isEmpty { steps.append("the check passed the bar drawn a frame late") }
        }
        let (offCurve, mutated) = Self.offCurveInAGap(frames, tick: tick)
        if !mutated.isEmpty {
            let (_, _, failing) = drawnAsSet(offCurve)
            let passed = mutated.filter { !failing.contains($0) }
            if !passed.isEmpty { steps.append("the check passed the bar drawn 2 pt off its curve after a missed tick (frames \(passed))") }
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
            // by the span's own progress and by the cap below (a tenth of the frames, with the
            // curve allowance), and a step past the span fails (`aCatchUpPastTheSpanFails`).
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
        // Either allowance after a missed tick, on more than a tenth of the frames, fails: a bar
        // that lags or skips is never hidden as missed ticks.
        let helped = relaxedFrames.union(lateFrames)
        if helped.count * 10 > frames.count {
            steps.append("\(helped.count) of \(frames.count) frames passed by an allowance after a missed tick: more than a tenth")
        }
        let lateSteps = lateFrames.count
        return Judgement(steps: steps, relaxed: relaxed, lateSteps: lateSteps, pops: pops,
                         largest: largest, largestTracking: largestTracking, largestFinger: largestFinger)
    }

    /// The glass as the bar set it, by collapse progress, from every gesture so far (never a drawn
    /// rect, and never a frame of the search sheet's morph): the collapse places the glass from
    /// the progress alone, so these models are the bar's own curve, sampled densely by the slow
    /// drags. Sorted by progress.
    private(set) var setModels: [(progress: Double, rect: CGRect)] = []

    mutating func learn(_ frames: [Sample]) {
        setModels += frames.filter { !$0.morphing }.map { ($0.progress, $0.model) }
        setModels.sort { $0.progress < $1.progress }
    }

    /// Drawn as set: each frame's drawn glass is this frame's model or the last frame's (the model
    /// may move after the frame's sample, before its commit). Around a missed tick (a gap of more
    /// than one and a half ticks between two samples) a commit can carry a model the probe never
    /// sampled: touches held up by the stall arrive together, and more than one model is set
    /// between two samples. That commit shows in the late sample itself or in the frame after it
    /// (the drawn rect is a frame behind its model): in those two frames only, a drawn rect on the
    /// bar's own curve (`setModels`, the models it set) at a progress strictly between this
    /// frame's sample and the last one's, every edge within half a point, is a model the bar set.
    /// Never where the bar retraces its path (`retraces`: a model or drawing from its earlier pass,
    /// drawn late, lies between the samples again), and never at a turn (`turns`), where the path just taken lies between the two samples. The
    /// cap on the frames that need it is the gesture's (`judge`). Returns the frames that fail
    /// (described, and their indices), and the frames the allowance passed.
    private func drawnAsSet(_ frames: [Sample]) -> (steps: [String], relaxed: Set<Int>, failing: Set<Int>) {
        let tick = Self.tick(frames)
        var steps: [String] = [], relaxed: Set<Int> = [], failing: Set<Int> = []
        for (index, s) in frames.enumerated() {
            let previousModel = index > 0 ? frames[index - 1].model : s.model
            guard Self.distance(s.drawn, s.model) > 1.5, Self.distance(s.drawn, previousModel) > 1.5 else { continue }
            let late = index > 0 && s.time - frames[index - 1].time > 1.5 * tick
            let afterLate = index > 1 && frames[index - 1].time - frames[index - 2].time > 1.5 * tick
            // Never where the bar retraces its path: when its path before the last move crossed a
            // progress strictly between the two samples, every model it set there, sampled or
            // not, and every drawing of them, lies between them again, and a bar drawn late
            // replays one. A bar that moves one way never retraces: its older path lies outside
            // the span, off the curve between the two samples.
            let retraces = Self.retraces(frames, at: index)
            // Nor at a turn: between two samples either side of a turn lies the path the bar just
            // took, every model it set there, so a bar drawn frames late would pass as one the
            // probe missed. A turn under a stall has no allowance: drawn as set, or it fails.
            if late || afterLate, !retraces, !Self.turns(frames, at: index), onCurve(s.drawn, between: frames[index - 1], and: s) {
                relaxed.insert(index)
                continue
            }
            failing.insert(index)
            steps.append(String(format: "frame %d: drawn %.1f,%.1f %.1fx%.1f, set %.1f,%.1f %.1fx%.1f", index,
                                s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
                                s.model.minX, s.model.minY, s.model.width, s.model.height))
        }
        return (steps, relaxed, failing)
    }

    /// Whether the bar's path before the last move crossed a progress strictly between the last
    /// sample's and this one's: the bar is going back over a path it took. The path, not only the
    /// samples: between two samples the bar passed every progress between theirs and was drawn
    /// there in frames the probe saw only as drawn rects, so a late frame replaying one of those
    /// drawings lies on the curve between the samples again (Codex round 5's case). The last move
    /// itself is the turn rule's (`turns`).
    private static func retraces(_ frames: [Sample], at index: Int) -> Bool {
        guard index >= 3 else { return false }
        let (low, high) = (min(frames[index - 1].progress, frames[index].progress), max(frames[index - 1].progress, frames[index].progress))
        return (1...(index - 2)).contains { k in
            let (a, b) = (min(frames[k - 1].progress, frames[k].progress), max(frames[k - 1].progress, frames[k].progress))
            return min(b, high) - max(a, low) > 0.000_1
        }
    }

    /// Whether the bar's progress moves the other way from the last sample to this one than in
    /// its last move before (a held bar's last move counts).
    private static func turns(_ frames: [Sample], at index: Int) -> Bool {
        let now = frames[index].progress - frames[index - 1].progress
        guard abs(now) > 0.000_1 else { return false }
        for k in stride(from: index - 1, to: 0, by: -1) {
            let before = frames[k].progress - frames[k - 1].progress
            if abs(before) > 0.000_1 { return (before > 0) != (now > 0) }
        }
        return false
    }

    /// The probe's tick: the median time between two samples.
    static func tick(_ frames: [Sample]) -> Double {
        let gaps = zip(frames.dropFirst(), frames).map { $0.time - $1.time }.filter { $0 > 0 }.sorted()
        return gaps.isEmpty ? 1.0 / 60 : gaps[gaps.count / 2]
    }

    /// Whether `r` is the bar's own glass at a progress strictly between samples `a` and `b`: on
    /// the curve through their models and every model the bar set at a progress between theirs
    /// (`setModels`), straight between two neighbouring models, every edge within half a point.
    private func onCurve(_ r: CGRect, between a: Sample, and b: Sample) -> Bool {
        let (low, high) = a.progress < b.progress ? (a, b) : (b, a)
        guard high.progress - low.progress > 0.0001 else { return false }
        let inside = setModels.filter { $0.progress > low.progress && $0.progress < high.progress }
        let points = [(progress: low.progress, rect: low.model)] + inside + [(progress: high.progress, rect: high.model)]
        for (p, q) in zip(points, points.dropFirst()) {
            guard let t = Self.along(r, from: p.rect, to: q.rect) else { continue }
            let progress = p.progress + t * (q.progress - p.progress)
            if progress > low.progress, progress < high.progress { return true }
        }
        return false
    }

    /// Where `r` lies on the straight line from `a` to `b` (0 at `a`, 1 at `b`), every edge within
    /// half a point, or nil. Two models less than half a point apart: their middle, if `r` is
    /// within half a point of it.
    private static func along(_ r: CGRect, from a: CGRect, to b: CGRect) -> Double? {
        let ea = [a.minX, a.minY, a.maxX, a.maxY], eb = [b.minX, b.minY, b.maxX, b.maxY], er = [r.minX, r.minY, r.maxX, r.maxY]
        guard let k = (0..<4).max(by: { abs(eb[$0] - ea[$0]) < abs(eb[$1] - ea[$1]) }) else { return nil }
        let t = abs(eb[k] - ea[k]) > 0.5 ? (er[k] - ea[k]) / (eb[k] - ea[k]) : 0.5
        guard t >= 0, t <= 1 else { return nil }
        return (0..<4).allSatisfy({ abs(ea[$0] + t * (eb[$0] - ea[$0]) - er[$0]) <= 0.5 }) ? Double(t) : nil
    }

    /// The frames with a missed tick made and the bar drawn off its curve in it (the check's own
    /// test): at up to three frames where the bar moved more than 3 pt (the first, the middle and
    /// the last such), the frame's sample is made two ticks late and its glass drawn at the middle
    /// of the last frame's model and this one's, grown by 2 pt on every edge. A grown glass is off
    /// the bar's curve at every progress (the collapse never grows the glass's width and height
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
                          hostText: s.hostText, wideHostText: s.wideHostText, morphing: s.morphing)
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
                          hostText: s.hostText, wideHostText: s.wideHostText, morphing: s.morphing)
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
        String(format: "%.4f off %.2f trk %d p %.4f drawn %.2f %.2f %.2f %.2f model %.2f %.2f %.2f %.2f bar %.2f/%.2f anim %d %@ inset %.2f host %.2f %.2f %.2f wide %.2f %.2f %.2f '%@' '%@' morph %d",
               s.time, s.offset, s.tracking ? 1 : 0, s.progress, s.drawn.minX, s.drawn.minY, s.drawn.width, s.drawn.height,
               s.model.minX, s.model.minY, s.model.width, s.model.height, s.barTop, s.barAlpha, s.animations, s.keys, s.inset,
               s.host.minX, s.host.width, s.hostAlpha, s.wideHost.minX, s.wideHost.width, s.wideHostAlpha, s.hostText, s.wideHostText,
               s.morphing ? 1 : 0)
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
                      hostText: quoted[1], wideHostText: quoted[3], morphing: quoted[4].contains("morph 1"))
    }
}
