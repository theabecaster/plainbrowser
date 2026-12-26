import Foundation

/// The flight of the lost page (the error page's small game): where the plane and the torn strips
/// are, and nothing about how they look. No UIKit, so its rules are tested on macOS.
///
/// The world is the whole page, in units a little larger than a point: y runs up from the ground, x
/// from the page's leading edge. Time moves in fixed steps, so a run is the same at 60 and at 120 Hz.
nonisolated struct LostPageFlight: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case flying
        /// The round is lost: the plane sinks to the floor and the strips come to rest.
        case falling
        /// It lies there. The next tap starts a new run.
        case down
    }

    /// One strip of paper with its middle torn out.
    struct Strip: Equatable, Sendable {
        /// Its number in the run.
        let id: Int
        /// The strip's middle.
        var x: Double
        /// The middle of its gap.
        var gapY: Double
        var gap: Double
        var isPassed = false
    }

    /// What happened while time moved, for the haptics and the score.
    struct Events: Equatable, Sendable {
        var passed = 0
        var ended = false
    }

    enum Rule {
        /// Lower than this the gaps have no room to move: the page then draws the world smaller.
        static let leastHeight = 230.0
        /// Where a run begins, however high the page is.
        static let startsAt = 190.0
        /// The plane's middle and tilt as it lies on the ground, on its lower edge.
        static let liesAt = 9.5, liesTilt = -5.4
        static let fallLimit = -240.0
        static let step = 1.0 / 240
        /// A longer pause between two frames than this is not caught up: the run goes on from where it was.
        static let longestFrame = 0.05
        static let gravity = 400.0
        /// The upward speed a tap gives: about 30 units of climb.
        static let puff = 155.0
        /// It is paper: it glides down, never drops like a stone.
        static let sinkLimit = -115.0
        static let stripWidth = 46.0
        static let spacing = 200.0
        /// Time to find the tap before the first strip.
        static let firstStrip = 220.0
        /// The first strips teach the tap: wide gaps, slowly. Then it grows a little tighter and faster.
        static let gap = (first: 164.0, taught: 138.0, last: 106.0)
        static let speed = (first: 72.0, taught: 88.0, last: 120.0)
        static let taughtStrips = 4.0
        /// Strips until the gap and the speed reach their last values.
        static let easyStrips = 28.0
        /// How far one gap may lie from the one before it.
        static let gapStep = 44.0
        static let gapMargin = 16.0
    }

    /// The plane's outline for a touch, a little inside its paper: from its middle, level flight.
    static let outline: [SIMD2<Double>] = [[25, 0], [5, 8], [-14, 14], [-22, 1], [-18, -8], [8, -5]]

    private(set) var phase = Phase.flying
    private(set) var y: Double
    private(set) var velocity = 0.0
    /// Degrees, nose up positive. It follows the speed.
    private(set) var tilt = 0.0
    /// 0 to 1: how much of the last puff the wings still feel.
    private(set) var lift = 0.0
    private(set) var score = 0
    private(set) var strips: [Strip] = []
    /// How far the world has moved, for what lies far behind.
    private(set) var travelled = 0.0

    /// The field: as wide and as high as the page, with the plane `planeX` in from its left.
    private(set) var width: Double
    private(set) var height: Double
    let planeX: Double
    private let firstStrip: Double
    private var made = 0
    private var random: UInt64
    private var unspent = 0.0
    private var drift = 1.0

    /// A new run in a field of this size. The first puff is part of it. `firstStrip`: how far ahead of
    /// the plane the first strip's middle stands.
    init(width: Double, height: Double = Rule.leastHeight, planeX: Double = 110, firstStrip: Double = Rule.firstStrip, seed: UInt64) {
        self.firstStrip = firstStrip
        self.width = width
        self.height = max(height, Rule.leastHeight)
        self.planeX = planeX
        random = seed
        y = min(self.height * 0.55, Rule.startsAt)
        while (strips.last?.x ?? 0) < width + Rule.stripWidth { addStrip() }
        puff()
    }

    /// The field got another size (a fold, a turn): the run goes on in it.
    mutating func setField(width: Double, height: Double) {
        self.width = width
        self.height = max(height, Rule.leastHeight)
        for i in strips.indices {
            let low = strips[i].gap / 2 + Rule.gapMargin, before = strips[i].gapY
            strips[i].gapY = min(self.height - low, max(low, before))
            // In a gap the plane moves with it, so a turn never costs the round.
            if phase == .flying, abs(strips[i].x - planeX) < Rule.stripWidth { y += strips[i].gapY - before }
        }
        y = min(y, self.height - 12)
        while (strips.last?.x ?? 0) < width + Rule.stripWidth { addStrip() }
    }

    /// `values` for the `count`th strip: taught first, then slowly to the last value.
    private static func eased(_ values: (first: Double, taught: Double, last: Double), _ count: Int) -> Double {
        let n = Double(count)
        guard n > Rule.taughtStrips else {
            return values.first + (values.taught - values.first) * n / Rule.taughtStrips
        }
        let t = min(1, (n - Rule.taughtStrips) / (Rule.easyStrips - Rule.taughtStrips))
        return values.taught + (values.last - values.taught) * t
    }

    mutating func puff() {
        guard phase == .flying else { return }
        velocity = Rule.puff
        lift = 1
    }

    /// Moves the run on by `elapsed` seconds.
    mutating func advance(by elapsed: Double) -> Events {
        var events = Events()
        guard phase != .down else { return events }
        unspent += min(max(elapsed, 0), Rule.longestFrame)
        while unspent >= Rule.step, phase != .down {
            unspent -= Rule.step
            step(&events)
        }
        return events
    }

    /// The plane's height now, between two steps: smooth at any frame rate.
    var shownY: Double { phase == .down ? y : y + velocity * unspent }

    private mutating func step(_ events: inout Events) {
        let dt = Rule.step
        if phase == .falling { drift = max(0, drift - dt * 2.2) }
        let moved = Self.eased(Rule.speed, score) * drift * dt
        travelled += moved

        let limit = phase == .falling ? Rule.fallLimit : Rule.sinkLimit
        velocity = max(limit, velocity - Rule.gravity * dt)
        y += velocity * dt
        if y > height - 12 {
            y = height - 12
            velocity = min(velocity, 0)
        }
        lift = max(0, lift - dt * 4)
        // The nose goes up fast and tips over slowly.
        // A lost plane noses down, and comes level with the ground just over it.
        let wanted = velocity > 0 ? velocity / Rule.puff * 20 : max(-26, velocity / -Rule.sinkLimit * 24)
        let settles = phase == .falling && y < 50
        tilt += ((settles ? Rule.liesTilt : wanted) - tilt) * min(1, dt * (settles || wanted > tilt ? 16 : 6))

        for i in strips.indices {
            strips[i].x -= moved
            if phase == .flying, !strips[i].isPassed, strips[i].x + Rule.stripWidth / 2 < planeX - 20 {
                strips[i].isPassed = true
                score += 1
                events.passed += 1
            }
        }
        if let first = strips.first, first.x < -Rule.stripWidth { strips.removeFirst() }
        if (strips.last?.x ?? 0) < width + Rule.stripWidth { addStrip() }

        if phase == .flying, touches() {
            phase = .falling
            velocity = min(velocity, 30)
            events.ended = true
        }
        if phase == .falling, y <= Rule.liesAt {
            y = Rule.liesAt
            velocity = 0
            tilt = Rule.liesTilt
            phase = .down
        }
    }

    private func touches() -> Bool {
        let angle = tilt * .pi / 180, c = cos(angle), s = sin(angle)
        for p in Self.outline {
            let px = planeX + p.x * c - p.y * s, py = y + p.x * s + p.y * c
            if py <= 0 { return true }
            for strip in strips where abs(px - strip.x) < Rule.stripWidth / 2 && abs(py - strip.gapY) > strip.gap / 2 { return true }
        }
        return false
    }

    private mutating func addStrip() {
        let gap = Self.eased(Rule.gap, made)
        made += 1
        let low = gap / 2 + Rule.gapMargin, high = height - low
        let last = strips.last
        let from = last?.gapY ?? y
        let gapY = min(high, max(low, from + (unit() * 2 - 1) * Rule.gapStep))
        strips.append(Strip(id: made, x: last.map { $0.x + Rule.spacing } ?? planeX + firstStrip, gapY: gapY, gap: gap))
    }

    private mutating func unit() -> Double {
        random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(random >> 33) / Double(1 << 31)
    }
}
