import Foundation

/// The start screen going into the paper as the search sheet opens, and pressed up out of it as the
/// sheet leaves: when each part moves, and how it looks on the way. No UIKit, so the whole motion is
/// tested on macOS.
///
/// Each part has one number, its **share**: 0 under the paper, 1 at rest. One pose belongs to each
/// share, the same both ways, so a change of mind runs on from what is on screen.
nonisolated enum StartReliefMotion {
    enum Part: Int, CaseIterable, Sendable {
        /// Pressed out of the paper, in this order on the way back.
        case mark, button, shortcuts
        /// Small words are never embossed: they fade in once the shape they belong to is up.
        case sentence, captions

        var isShape: Bool { rawValue <= Part.shortcuts.rawValue }
    }

    /// One part's times, in seconds: up after the sheet starts to leave, under after it starts to come.
    struct Clock {
        var rises: TimeInterval, up: TimeInterval
        var sinks: TimeInterval, under: TimeInterval
    }

    /// A shape's way up, from its own start: the blank imprint stands, the color breaks through it,
    /// is all there, and the shape lies flat.
    static let printed = 0.085, breaks = 0.075, colored = 0.185, rests = 0.275
    /// The color's crest is half through: what the hand may feel.
    static let crest = 0.130

    /// Going under is quicker than coming up: the sheet comes from below and is over the shortcuts
    /// 0.06 s after the tap and over the mark at 0.12 s.
    static func clock(_ part: Part) -> Clock {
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
    static let goingFelt = clock(.shortcuts).under * (1 - crest / rests)
    static let comingFelt = clock(.shortcuts).rises + crest

    /// A new tab's start screen is made in front of the person: the same way up, this many times
    /// slower, 0.7 s in all.
    static let making = 1.6

    // MARK: Poses

    /// How a shape looks at one share.
    struct Pose: Equatable {
        /// How high the paper stands, as a share of `peak`; 0 is flat.
        var relief: Double
        /// How much of the color has come through, the highest places first (`through`).
        var cover: Double
        /// The live view's own shadows.
        var settled: Double
        /// The words on or in it.
        var words: Double
    }

    /// The imprint stands a little proud as the color breaks through; pictures are made there.
    static let peak = 1.22

    static func pose(_ share: Double) -> Pose {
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
    static func through(_ cover: Double, rank: Double) -> Double {
        let soft = 0.42
        return ramp(cover * (1 + soft) - (1 - rank), 0, soft)
    }

    /// The words that fade by themselves.
    static func fade(_ share: Double) -> Double { ramp(share, 0, 1) }

    static func ramp(_ x: Double, _ from: Double, _ to: Double) -> Double {
        let t = min(max((x - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: Under a finger

    /// The last share with no color yet: a finger that pulls the sheet down uncovers blank imprints.
    static let blank = breaks / rests

    /// A part's share while a finger holds the sheet, `uncovered` of its way down.
    static func held(_ part: Part, uncovered: Double) -> Double {
        guard part.isShape else { return 0 }
        let from = 0.15 * Double(part.rawValue)
        return blank * min(max((uncovered - from) / 0.5, 0), 1)
    }

    // MARK: Legs

    /// One part's way from where it stands to one of its two ends, on the media clock.
    struct Leg: Equatable {
        var from: Double, to: Double
        var begins: TimeInterval, length: TimeInterval

        var ends: TimeInterval { begins + length }

        func share(at time: TimeInterval) -> Double {
            // Exactly the end at the end: rounding must not leave a part a hair short of it.
            guard length > 0, time < ends else { return to }
            return from + (to - from) * min(max((time - begins) / length, 0), 1)
        }

        static func resting(_ share: Double) -> Leg { Leg(from: share, to: share, begins: 0, length: 0) }

        /// `part` leaving `share` at `start`. Part of the way takes that part of the time, and of the
        /// wait for its turn: a motion turned back answers at once. `pace`: how many times slower
        /// than beside the sheet (`making`).
        init(_ part: Part, up: Bool, from share: Double, start: TimeInterval, pace: Double = 1) {
            let clock = StartReliefMotion.clock(part)
            let way = (up ? 1 - share : share) * pace
            self.init(
                from: share, to: up ? 1 : 0,
                begins: start + (up ? clock.rises : clock.sinks) * way, length: (up ? clock.up : clock.under) * way
            )
        }

        init(from: Double, to: Double, begins: TimeInterval, length: TimeInterval) {
            self.from = from
            self.to = to
            self.begins = begins
            self.length = length
        }
    }
}
