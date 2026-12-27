import Foundation

/// The flight of the lost page (the error page's small game): where the plane and the torn strips
/// are, and nothing about how they look. No UIKit, so its rules are tested on macOS.
///
/// The world is the whole page: y runs up from the ground, x from the page's leading edge, in units
/// the page draws larger or smaller (`LostPageLayout`). Every height, kick and fall is a share of the
/// world's height, so a kick feels the same on every screen. Time moves in fixed steps, so a run is
/// the same at 60 and at 120 Hz.
nonisolated struct LostPageFlight: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case flying
        /// The round is lost: the world stands still and the plane drops.
        case falling
        /// It lies there.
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

    /// Where the numbers come from: docs/research/lost-page-flight.md.
    enum Rule {
        /// The height the lengths and speeds below are for.
        static let fullHeight = 598.0
        /// Lower than this the gaps have no room to move: the page then has no world.
        static let leastHeight = 300.0
        /// The plane's middle and tilt as it lies on the ground, on its lower edge.
        static let liesAt = 9.5, liesTilt = -5.4
        static let step = 1.0 / 240
        /// A longer pause between two frames than this is not caught up: the run goes on from where it was.
        static let longestFrame = 0.05
        static let gravity = 1200.0
        /// The upward speed a tap gives, however fast the fall before: 51 units of climb, its top after 0.29 s.
        static let kick = 350.0
        /// The top of the first kick, from the ground: high enough to look ahead before the next.
        static let takeOff = 270.0
        static let fallLimit = -460.0
        /// Touched: a small knock, then the same gravity.
        static let knock = 110.0
        static let stripWidth = 46.0
        static let spacing = 205.0
        /// Time to find the tap before the first strip.
        static let firstStrip = 285.0
        /// The first strips teach the tap: wide gaps. Then they grow a little tighter and faster.
        static let gap = (first: 200.0, taught: 176.0, last: 152.0)
        static let speed = (first: 135.0, taught: 142.0, last: 160.0)
        static let taughtStrips = 4.0
        /// Strips until the gap and the speed reach their last values.
        static let easyStrips = 28.0
        /// How far one gap may lie from the one before it.
        static let gapStep = 110.0
        static let gapMargin = 40.0
        /// The part of a gap the plane itself fills: it has one size, so in a low world this part stays.
        static let planeRoom = 48.0
        /// The nose: up on the kick, and there until the plane falls this fast; then down with the
        /// speed, to a dive at the top speed.
        static let noseUp = 24.0, noseHolds = -110.0, noseDown = -76.0
    }

    /// The plane's outline for a touch, a little inside its paper: from its middle, level flight.
    static let outline: [SIMD2<Double>] = [[29, -5.2], [4, 1.6], [-23, 8], [-30, 0], [-28, -10.4], [0, -7.6]]

    private(set) var phase = Phase.flying
    private(set) var y = Rule.liesAt
    private(set) var velocity = 0.0
    /// Degrees, nose up positive. It follows the speed.
    private(set) var tilt = Rule.liesTilt
    /// 0 to 1: how much of the last kick the wings still feel.
    private(set) var lift = 0.0
    private(set) var score = 0
    private(set) var strips: [Strip] = []
    /// How far the world has moved, for what lies far behind.
    private(set) var travelled = 0.0

    /// The field: as wide and as high as the page, with the plane `planeX` in from its left.
    private(set) var width: Double
    private(set) var height: Double
    private(set) var planeX: Double
    /// The world's height as a part of the full one: a lower world has smaller kicks and falls.
    var share: Double { height / Rule.fullHeight }
    private let firstStrip: Double
    private var made = 0
    private var random: UInt64
    private var unspent = 0.0
    /// The first kick is under way: the ground it leaves is no loss.
    private var takesOff = true

    /// A new run in a field of this size: the plane jumps up from where it lies. `firstStrip`: how far
    /// ahead of the plane the first strip's middle stands.
    init(width: Double, height: Double = Rule.fullHeight, planeX: Double = 110, firstStrip: Double = Rule.firstStrip, seed: UInt64) {
        self.firstStrip = firstStrip
        self.width = width
        self.height = max(height, Rule.leastHeight)
        self.planeX = planeX
        random = seed
        while (strips.last?.x ?? 0) < width + Rule.stripWidth { addStrip() }
        velocity = (2 * Rule.gravity * share * (Rule.takeOff * share - Rule.liesAt)).squareRoot()
        lift = 1
    }

    /// The field got another size (a fold, a turn), with the plane `planeX` in from its left: the run
    /// goes on in it. The plane waits level where the next tap can only help, so a turn never costs
    /// the round.
    mutating func setField(width: Double, height: Double, planeX: Double) {
        let before = share, moved = planeX - self.planeX
        self.width = width
        self.height = max(height, Rule.leastHeight)
        self.planeX = planeX
        let grown = share / before
        for i in strips.indices {
            strips[i].x += moved
            strips[i].gap = Self.scaled(gap: (strips[i].gap - Rule.planeRoom) / before + Rule.planeRoom, share)
            let low = strips[i].gap / 2 + Rule.gapMargin * share
            strips[i].gapY = min(self.height - low, max(low, strips[i].gapY * grown))
        }
        while (strips.last?.x ?? 0) < width + Rule.stripWidth { addStrip() }
        guard phase == .flying else {
            y = max(Rule.liesAt, min(y * grown, self.height - 12))
            return
        }
        // Room under the tail with the nose up, and over it for one kick, in the gap it is in or comes
        // to in that kick.
        let climb = Rule.kick * Rule.kick / (2 * Rule.gravity) * share + 14
        let gap = strips.first { $0.x - planeX > -57 && $0.x - planeX < 105 }
        let floor = gap.map { $0.gapY - $0.gap / 2 } ?? 0, top = gap.map { $0.gapY + $0.gap / 2 } ?? self.height
        y = max(floor + 25, min(y * grown, top - climb))
        velocity = 0
        tilt = Rule.noseUp
        takesOff = false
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

    private static func scaled(gap: Double, _ share: Double) -> Double { Rule.planeRoom + (gap - Rule.planeRoom) * share }

    /// A tap: up it goes, however fast it fell. The first kick is higher, and a tap in it takes nothing away.
    mutating func puff() {
        guard phase == .flying else { return }
        velocity = max(velocity, Rule.kick * share)
        lift = 1
    }

    #if DEBUG
    /// A steady player would tap now (the pilot of films and tests).
    var wantsKick: Bool {
        guard phase == .flying, velocity < 60 * share else { return false }
        let next = strips.first { $0.x + Rule.stripWidth / 2 > planeX - 24 }
        return y < (next?.gapY ?? 0) - 24 * share
    }
    #endif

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
    var shownY: Double { phase == .down ? y : max(Rule.liesAt, y + velocity * unspent) }

    /// Off the ground, or just taking off.
    var isOffTheGround: Bool { shownY > Rule.liesAt }
    /// No strip is near enough to touch for a while yet.
    var isClear: Bool { strips.allSatisfy { $0.isPassed || $0.x - planeX > 130 } }

    /// The nose for a speed: up and held there, then down faster and faster.
    static func nose(at velocity: Double, share: Double = 1) -> Double {
        let fall = min(1, max(0, (Rule.noseHolds * share - velocity) / ((Rule.noseHolds - Rule.fallLimit) * share)))
        return Rule.noseUp + (Rule.noseDown - Rule.noseUp) * fall * fall.squareRoot()
    }

    private mutating func step(_ events: inout Events) {
        let dt = Rule.step
        let before = velocity
        velocity = max(Rule.fallLimit * share, velocity - Rule.gravity * share * dt)
        y += (before + velocity) / 2 * dt
        if y > height - 12 {
            y = height - 12
            velocity = min(velocity, 0)
        }
        lift = max(0, lift - dt * 4)
        // Up within a few frames of the kick; on the way down it is the speed's own angle. A lost
        // plane comes level just over the ground.
        let settles = phase == .falling && velocity < 0 && y < 45
        let wanted = settles ? Rule.liesTilt : Self.nose(at: velocity, share: share)
        tilt += (wanted - tilt) * min(1, dt * 45)

        // A lost round's world stands still.
        guard phase == .flying else {
            if y <= Rule.liesAt {
                y = Rule.liesAt
                velocity = 0
                tilt = Rule.liesTilt
                phase = .down
            }
            return
        }
        let moved = Self.eased(Rule.speed, score) * dt
        travelled += moved
        for i in strips.indices {
            strips[i].x -= moved
            if !strips[i].isPassed, strips[i].x + Rule.stripWidth / 2 < planeX - 22 {
                strips[i].isPassed = true
                score += 1
                events.passed += 1
            }
        }
        if let first = strips.first, first.x < -Rule.stripWidth { strips.removeFirst() }
        if (strips.last?.x ?? 0) < width + Rule.stripWidth { addStrip() }

        if takesOff, velocity <= 0 { takesOff = false }
        if touches() {
            phase = .falling
            velocity = Rule.knock * share
            events.ended = true
        }
    }

    private func touches() -> Bool {
        let angle = tilt * .pi / 180, c = cos(angle), s = sin(angle)
        for p in Self.outline {
            let px = planeX + p.x * c - p.y * s, py = y + p.x * s + p.y * c
            if py <= 0, !takesOff { return true }
            for strip in strips where abs(px - strip.x) < Rule.stripWidth / 2 && abs(py - strip.gapY) > strip.gap / 2 { return true }
        }
        return false
    }

    private mutating func addStrip() {
        let gap = Self.scaled(gap: Self.eased(Rule.gap, made), share)
        made += 1
        let low = gap / 2 + Rule.gapMargin * share, high = height - low
        let last = strips.last
        let from = last?.gapY ?? Rule.takeOff * share * 0.85
        let gapY = min(high, max(low, from + (unit() * 2 - 1) * Rule.gapStep * share))
        strips.append(Strip(id: made, x: last.map { $0.x + Rule.spacing } ?? planeX + firstStrip, gapY: gapY, gap: gap))
    }

    private mutating func unit() -> Double {
        random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(random >> 33) / Double(1 << 31)
    }
}
