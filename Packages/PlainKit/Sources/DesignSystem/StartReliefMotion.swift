import Foundation

/// The start screen going into the paper as the search sheet opens, and pressed up out of it as the
/// sheet leaves: when each part moves, and how it looks on the way. No UIKit, so the whole motion is
/// tested on macOS.
///
/// Each part has one number, its **share**: 0 under the paper, 1 at rest. One pose belongs to each
/// share, the same both ways, so a change of mind runs on from what is on screen.
package nonisolated enum StartReliefMotion {
    package enum Part: Int, CaseIterable, Sendable {
        /// Pressed out of the paper, in this order on the way back.
        case mark, button, shortcuts
        /// Small words are never embossed: they fade in once the shape they belong to is up.
        case sentence, captions

        package var isShape: Bool { rawValue <= Part.shortcuts.rawValue }
    }

    /// One part's times, in seconds: up after the sheet starts to leave, under after it starts to come.
    package struct Clock {
        package var rises: TimeInterval, up: TimeInterval
        package var sinks: TimeInterval, under: TimeInterval
    }

    /// A shape's way up, from its own start: the blank imprint stands, the color breaks through it,
    /// is all there, and the shape lies flat.
    package static let printed = 0.085, breaks = 0.075, colored = 0.185, rests = 0.275
    /// The color's crest is half through: what the hand may feel.
    package static let crest = 0.130

    /// Going under is quicker than coming up: the sheet comes from below and is over the shortcuts
    /// 0.06 s after the tap and over the mark at 0.12 s.
    package static func clock(_ part: Part) -> Clock {
        switch part {
        case .mark: Clock(rises: 0.030, up: rests, sinks: 0.012, under: 0.11)
        case .button: Clock(rises: 0.095, up: rests, sinks: 0.006, under: 0.11)
        case .shortcuts: Clock(rises: 0.160, up: rests, sinks: 0, under: 0.11)
        case .sentence: Clock(rises: 0.185, up: 0.150, sinks: 0, under: 0.07)
        case .captions: Clock(rises: 0.315, up: 0.120, sinks: 0, under: 0.06)
        }
    }

    /// The one tap of each way (owner, 2026-12-22): the shortcuts' color half gone, and the last
    /// shape breaking through. Seconds from the motion's start.
    package static let goingFelt = clock(.shortcuts).under * (1 - crest / rests)
    package static let comingFelt = clock(.shortcuts).rises + crest

    /// A new tab's start screen is made in front of the person: the same way up, this many times
    /// slower, 0.7 s in all.
    package static let making = 1.6

    // MARK: Poses

    /// How a shape looks at one share.
    package struct Pose: Equatable {
        /// How high the paper stands, as a share of `peak`; 0 is flat.
        package var relief: Double
        /// How much of the color has come through, the highest places first (`through`).
        package var cover: Double
        /// The live view's own shadows.
        package var settled: Double
        /// The words on or in it.
        package var words: Double

        package init(relief: Double, cover: Double, settled: Double, words: Double) {
            self.relief = relief
            self.cover = cover
            self.settled = settled
            self.words = words
        }
    }

    /// The imprint stands a little proud as the color breaks through; pictures are made there.
    package static let peak = 1.22

    package static func pose(_ share: Double) -> Pose {
        let s = share * rests
        let left = 1 - min(max(s / printed, 0), 1)
        let up = (1 - left * left * left) * (1 + (peak - 1) * ramp(s, 0.05, crest))
        return Pose(
            relief: up / peak * (1 - ramp(s, crest + 0.01, rests)),
            cover: ramp(s, breaks, colored),
            settled: ramp(s, colored - 0.02, rests),
            words: ramp(s, colored - 0.03, rests)
        )
    }

    /// How much of the color shows at a place whose turn is `rank` (1 first, 0 last).
    package static func through(_ cover: Double, rank: Double) -> Double {
        let soft = 0.42
        return ramp(cover * (1 + soft) - (1 - rank), 0, soft)
    }

    /// The words that fade by themselves.
    package static func fade(_ share: Double) -> Double { ramp(share, 0, 1) }

    package static func ramp(_ x: Double, _ from: Double, _ to: Double) -> Double {
        let t = min(max((x - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: Under a finger

    /// The last share with no color yet: a finger that pulls the sheet down uncovers blank imprints.
    package static let blank = breaks / rests

    /// A part's share while a finger holds the sheet, `uncovered` of its way down.
    package static func held(_ part: Part, uncovered: Double) -> Double {
        guard part.isShape else { return 0 }
        let from = 0.15 * Double(part.rawValue)
        return blank * min(max((uncovered - from) / 0.5, 0), 1)
    }

    // MARK: Legs

    /// One part's way from where it stands to one of its two ends, on the media clock.
    package struct Leg: Equatable {
        package var from: Double, to: Double
        package var begins: TimeInterval, length: TimeInterval

        package var ends: TimeInterval { begins + length }

        package func share(at time: TimeInterval) -> Double {
            // Exactly the end at the end: rounding must not leave a part a hair short of it.
            guard length > 0, time < ends else { return to }
            return from + (to - from) * min(max((time - begins) / length, 0), 1)
        }

        package static func resting(_ share: Double) -> Leg { Leg(from: share, to: share, begins: 0, length: 0) }

        /// `part` leaving `share` at `start`. Part of the way takes that part of the time, and of the
        /// wait for its turn: a motion turned back answers at once. `pace`: how many times slower
        /// than beside the sheet (`making`).
        package init(_ part: Part, up: Bool, from share: Double, start: TimeInterval, pace: Double = 1) {
            let clock = StartReliefMotion.clock(part)
            let way = (up ? 1 - share : share) * pace
            self.init(
                from: share, to: up ? 1 : 0,
                begins: start + (up ? clock.rises : clock.sinks) * way, length: (up ? clock.up : clock.under) * way
            )
        }

        package init(from: Double, to: Double, begins: TimeInterval, length: TimeInterval) {
            self.from = from
            self.to = to
            self.begins = begins
            self.length = length
        }
    }

    // MARK: Ways

    /// A part's legs, one after the other: what it does now, and what it is already bound to do (a
    /// new tab's start screen is still coming up when it is told to go under the sheet).
    package struct Way: Equatable {
        /// `leg` holds from `since` until the next one's.
        package struct Stretch: Equatable {
            package var since: TimeInterval
            package var leg: Leg
        }

        package private(set) var stretches: [Stretch]

        package init(resting share: Double) { stretches = [Stretch(since: -.infinity, leg: .resting(share))] }

        package func share(at time: TimeInterval) -> Double {
            (stretches.last { $0.since <= time } ?? stretches[0]).leg.share(at: time)
        }

        package var leg: Leg { stretches[stretches.count - 1].leg }

        /// The part leaves for one of its ends at `start`, from where it is then. What was planned
        /// after that is off, and so is what `now` has left behind.
        package mutating func turn(_ part: Part, up: Bool, at start: TimeInterval, now: TimeInterval, pace: Double = 1) {
            let from = share(at: start)
            stretches.removeAll { $0.since >= start }
            if let current = stretches.lastIndex(where: { $0.since <= now }) { stretches.removeFirst(current) }
            stretches.append(Stretch(since: start, leg: Leg(part, up: up, from: from, start: start, pace: pace)))
        }

        /// The corners of the way in time, and points between them `step` apart at most.
        package func points(step: TimeInterval) -> [(time: TimeInterval, share: Double)] {
            var points: [(time: TimeInterval, share: Double)] = []
            for (index, stretch) in stretches.enumerated() {
                let next = index + 1 < stretches.count ? stretches[index + 1].since : .infinity
                let begin = max(stretch.since, stretch.leg.begins), end = min(stretch.leg.ends, next)
                guard begin.isFinite, end > begin else { continue }
                let count = max(1, Int(((end - begin) / step).rounded(.up)))
                for i in 0 ... count {
                    let time = i == count ? end : begin + (end - begin) * Double(i) / Double(count)
                    points.append((time, stretch.leg.share(at: time)))
                }
            }
            return points
        }
    }

    // MARK: Felt

    /// When a shape's color is half through on `leg`; nil where the leg does not pass there.
    package static func felt(on leg: Leg) -> TimeInterval? {
        guard leg.from != leg.to else { return nil }
        let way = (crest / rests - leg.from) / (leg.to - leg.from)
        return way > 0 && way < 1 ? leg.begins + leg.length * way : nil
    }
}
