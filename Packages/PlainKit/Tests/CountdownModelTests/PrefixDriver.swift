import Testing

extension Explorer {
    /// One target step in a deterministic prefix driven by `Explorer.drive`.
    struct Goal: Sendable {
        let name: String
        let match: @Sendable (World, Ev) -> Bool

        init(_ name: String, match: @escaping @Sendable (World, Ev) -> Bool) {
            self.name = name
            self.match = match
        }

        /// Matches an exact event once it becomes enabled.
        static func event(_ ev: Ev) -> Goal {
            Goal(ev.description) { _, candidate in candidate == ev }
        }
    }

    /// Hook passed to `Explorer.drive` / `Explorer.settlePhone` callers before and after each
    /// applied event (both helper steps and goal steps).
    enum DriveHook {
        case before(World, Ev)
        case after(World, Ev)
    }

    /// Stated, deterministic preference order for "time/system" events taken while waiting for a
    /// goal event to become enabled:
    ///   0. Due reminder fires (`.fire`, `.sFire`) — mandatory in `World.enabled` whenever due.
    ///   1. Queued OS/ActivityKit/NSE call completions (`.nApply`, `.aApply`, `.nseApply`).
    ///   2. NSE progress (`.nseStep`, `.nseDeadline`).
    ///   3. Fast path and waiting-tap intake (`.fastStep`, `.fastDeadline`, `.takeTap`).
    ///   4. Serial queue steps (`.appStep`, `.sStep`).
    ///   5. In-flight queue read completion (`.queueRead`).
    ///   6. Starting an owed queue read (`.readStart`, `.sRead`).
    ///   7. Advancing server time (`.tick`).
    /// Pushes, outbox dispatches, taps, sender changes, and failure/fault events are never taken
    /// automatically, so a prefix only triggers them when named as a goal.
    static func systemEventRank(_ e: Ev) -> Int? {
        switch e {
        case .fire, .sFire: 0
        case .nApply, .aApply, .nseApply: 1
        case .nseStep, .nseDeadline: 2
        case .fastStep, .fastDeadline, .takeTap: 3
        case .appStep, .sStep: 4
        case .queueRead: 5
        case .readStart, .sRead: 6
        case .tick: 7
        default: nil
        }
    }

    /// Stated, deterministic preference order for settling one phone's instant and OS work after
    /// a prefix's goals complete (no new reads and no ticks; due fires still run first because
    /// `World.enabled` requires them).
    static func settleEventRank(_ e: Ev, phone p: Int) -> Int? {
        switch e {
        case .fire, .sFire: 0
        case .nApply(let q), .aApply(let q), .nseApply(let q): q == p ? 1 : nil
        case .nseStep(let q), .nseDeadline(let q): q == p ? 2 : nil
        case .fastStep(let q), .fastDeadline(let q), .takeTap(let q): q == p ? 3 : nil
        case .appStep(let q): q == p ? 4 : nil
        default: nil
        }
    }

    /// Drives `world` through `goals` in order, reusing `World.enabled(_:)` and
    /// `World.apply(_:_:_:)`. For each goal, takes the first enabled event matching the goal
    /// predicate; if none matches, takes the highest-priority enabled time/system event
    /// (`systemEventRank`) up to `maxStepsPerGoal` steps. Records an `Issue` naming the prefix,
    /// the goal, and the enabled list if a goal cannot proceed or exceeds `maxStepsPerGoal`.
    ///
    /// Returning `false` from `observe` stops the drive early (for example after a differential
    /// mismatch or property failure).
    @discardableResult
    static func drive(
        _ world: inout World,
        _ cfg: Config,
        goals: [Goal],
        cov: inout Coverage,
        label: String = "prefix",
        maxStepsPerGoal: Int = 40,
        observe: (DriveHook) -> Bool = { _ in true }
    ) -> Bool {
        for goal in goals {
            var reached = false
            for _ in 0..<maxStepsPerGoal {
                let enabled = world.enabled(cfg)
                if let hit = enabled.first(where: { goal.match(world, $0) }) {
                    if !observe(.before(world, hit)) { return false }
                    world.apply(hit, cfg, &cov)
                    if !observe(.after(world, hit)) { return false }
                    reached = true
                    break
                }
                var pick: Ev?
                var best = Int.max
                for ev in enabled {
                    if let rank = systemEventRank(ev), rank < best {
                        best = rank
                        pick = ev
                    }
                }
                guard let helper = pick else {
                    let list = enabled.map(\.description).joined(separator: ", ")
                    Issue.record("[\(label)] goal '\(goal.name)' cannot proceed; enabled: [\(list)]")
                    return false
                }
                if !observe(.before(world, helper)) { return false }
                world.apply(helper, cfg, &cov)
                if !observe(.after(world, helper)) { return false }
            }
            if !reached {
                let list = world.enabled(cfg).map(\.description).joined(separator: ", ")
                Issue.record("[\(label)] goal '\(goal.name)' not reached within \(maxStepsPerGoal) steps; enabled: [\(list)]")
                return false
            }
        }
        return true
    }

    /// Settles one phone's instant and OS work (`settleEventRank`) up to `maxSteps`, recording an
    /// `Issue` if it does not converge within the bound.
    @discardableResult
    static func settlePhone(
        _ world: inout World,
        _ cfg: Config,
        phone p: Int,
        cov: inout Coverage,
        label: String = "prefix",
        maxSteps: Int = 40,
        observe: (DriveHook) -> Bool = { _ in true }
    ) -> Bool {
        for _ in 0..<maxSteps {
            let enabled = world.enabled(cfg)
            var pick: Ev?
            var best = Int.max
            for ev in enabled {
                if let rank = settleEventRank(ev, phone: p), rank < best {
                    best = rank
                    pick = ev
                }
            }
            guard let next = pick else { return true }
            if !observe(.before(world, next)) { return false }
            world.apply(next, cfg, &cov)
            if !observe(.after(world, next)) { return false }
        }
        let list = world.enabled(cfg).map(\.description).joined(separator: ", ")
        Issue.record("[\(label)] settle for p\(p) did not finish within \(maxSteps) steps; enabled: [\(list)]")
        return false
    }
}
