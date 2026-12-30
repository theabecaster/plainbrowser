import Foundation

/// Where the plane and the torn strips of the error page's small game are. No UIKit, so its rules are
/// tested on macOS.
///
/// y runs up from the ground, x from the page's leading edge, in units the page scales
/// (`LostPageLayout`). Every height, kick and fall is a share of the world's height, so a kick feels
/// the same on every screen. Time moves in fixed steps, so a run is the same at 60 and at 120 Hz.
nonisolated struct LostPageFlight: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case flying
        case falling
        case down
    }

    struct Strip: Equatable, Sendable {
        let id: Int
        var x: Double
        var gapY: Double
        var gap: Double
        var isPassed = false
    }

    struct Events: Equatable, Sendable {
        var passed = 0
        var ended = false
    }

    /// The flight's numbers, in units of the world and seconds.
    enum Rule {
        /// The height the lengths and speeds below are for.
        static let fullHeight = 598.0
        /// Lower than this the gaps have no room to move: the page then has no world.
        static let leastHeight = 300.0
        static let liesAt = 9.5, liesTilt = -5.4
        static let step = 1.0 / 240
        /// A pause between two frames longer than this is not caught up.
        static let longestFrame = 0.05
        static let gravity = 1200.0
        /// The upward speed a tap gives, however fast the fall before.
        static let kick = 350.0
        static let takeOff = 270.0
        static let fallLimit = -460.0
        static let knock = 110.0
        static let stripWidth = 46.0
        static let spacing = 205.0
        static let firstStrip = 285.0
        /// The first strips teach the tap: wide gaps. Then they grow a little tighter and faster.
        static let gap = (first: 200.0, taught: 176.0, last: 152.0)
        static let speed = (first: 135.0, taught: 142.0, last: 160.0)
        static let taughtStrips = 4.0
        static let easyStrips = 28.0
        static let gapStep = 110.0
        static let gapMargin = 40.0
        /// The part of a gap the plane itself fills: it has one size, so in a low world this part stays.
        static let planeRoom = 48.0
        /// The nose: up on the kick, held until the plane falls this fast, then down with the speed.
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
    private(set) var travelled = 0.0

    /// The field: as wide and as high as the page, with the plane `planeX` in from its left.
    private(set) var width: Double
    private(set) var height: Double
    private(set) var planeX: Double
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

    /// The field got another size (a fold, a turn): the run goes on in it. The plane waits level where
    /// the next tap can only help, so a turn never costs the round.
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

    private static func eased(_ values: (first: Double, taught: Double, last: Double), _ count: Int) -> Double {
        let n = Double(count)
        guard n > Rule.taughtStrips else {
            return values.first + (values.taught - values.first) * n / Rule.taughtStrips
        }
        let t = min(1, (n - Rule.taughtStrips) / (Rule.easyStrips - Rule.taughtStrips))
        return values.taught + (values.last - values.taught) * t
    }

    private static func scaled(gap: Double, _ share: Double) -> Double { Rule.planeRoom + (gap - Rule.planeRoom) * share }

    /// A tap: up it goes. The first kick is higher, and a tap in it takes nothing away.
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

    var isOffTheGround: Bool { shownY > Rule.liesAt }
    /// No strip is near enough to touch for a while yet.
    var isClear: Bool { strips.allSatisfy { $0.isPassed || $0.x - planeX > 130 } }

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
