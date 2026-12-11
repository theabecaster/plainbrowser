// The explorer: every interleaving of the enabled events from a seed state to a bounded depth
// (depth-first, states deduplicated by fingerprint, deepened one level at a time until a state
// cap), and long random walks over every family.
// Every reachable state is checked; a failure keeps the shortest trace that reached it.

struct Report: Sendable, CustomStringConvertible {
    var name = ""
    var states = 0
    var completeDepth = 0
    var truncated = false
    /// Iterative deepening: the depth whose search hit the state cap.
    var stoppedAt: Int?
    /// Random walks: `completeDepth` is the walk length, not an exhaustive depth.
    var walk = false
    var quiescentChecks = 0
    var eventualChecks = 0
    var failures: [String: (Failure, [Ev])] = [:]
    var coverage = Coverage()

    mutating func record(_ f: Failure, _ trace: [Ev]) {
        let key = f.property
        if let old = failures[key], old.1.count <= trace.count { return }
        failures[key] = (f, trace)
    }

    var description: String {
        let stop = stoppedAt.map { ", depth \($0) stopped at the state cap" } ?? ""
        let reach = walk ? "walks of \(completeDepth) events" : "every interleaving to depth \(completeDepth)"
        var s = "\(name): \(states) states, \(reach)\(truncated ? " (truncated)" : "")\(stop), \(quiescentChecks) quiescent checks, \(eventualChecks) completions"
        for (_, (f, trace)) in failures.sorted(by: { $0.key < $1.key }) {
            s += "\n  FAIL \(f)\n    trace (\(trace.count)): " + trace.map(\.description).joined(separator: " | ")
        }
        return s
    }
}

/// A small deterministic generator (SplitMix64), so every walk can be replayed from its seed.
struct SplitMix: Sendable {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

enum Explorer {
    /// Checks every property on `w`; true when one failed.
    @discardableResult
    static func check(_ w: World, _ cfg: Config, _ trace: [Ev], eventual: Bool, into r: inout Report) -> Bool {
        var failed = false
        func add(_ f: Failure) { failed = true; r.record(f, trace) }
        for f in w.alwaysFailures(cfg) { add(f) }
        for p in w.phones.indices where w.quiescent(p, cfg) {
            r.quiescentChecks += 1
            for f in w.quiescentFailures(p, cfg) { add(f) }
        }
        for f in w.senderQuiescentFailures(cfg) { add(f) }
        for f in w.wallClockFailures(cfg) { add(f) }
        if eventual {
            r.eventualChecks += 1
            for f in w.eventualFailures(cfg) { add(f) }
        }
        return failed
    }

    /// Seed states, each reached by a fixed prefix, so the bounded search starts where the
    /// interesting interleavings are. The budgets count from the seed.
    static func seeds(_ cfg: Config) -> [(String, World, [Ev])] {
        var out: [(String, World, [Ev])] = []
        var cov = Coverage()
        var all = cfg
        all.families = Set(Family.allCases)
        all.budget = Budget(taps: 9, senderChanges: 9, crashes: 9, reboots: 9, samples: 9, wallJumps: 9, hides: 9,
                            signOuts: 9, blocks: 9, mutes: 9, swipes: 9, drops: 9, refusals: 9, nse: 9,
                            failures: 9, membership: 9, suspends: 9, auth: 9)
        var w = World.initial(cfg)
        var trace: [Ev] = []
        func run(_ e: Ev) { w.apply(e, all, &cov); trace.append(e) }
        func settle() {
            let (s, _) = w.completed(cfg, pushes: false)
            w = s
            trace.append(.settled)
        }
        func reset(_ x: World) -> World { var y = x; y.used = Array(repeating: 0, count: Family.allCases.count); return y }
        out.append(("start", reset(w), trace))
        if cfg.senderPhone { run(.sendAccepted); run(.sRead) }
        run(.sample(0, 0)); run(.sample(1, 0)); run(.readStart(0)); run(.queueRead(0)); run(.readStart(1)); run(.queueRead(1))
        out.append(("held", reset(w), trace))
        run(.tap(0, .inn)); settle()
        out.append(("p0 in", reset(w), trace))
        run(.tap(1, .inn)); settle()
        out.append(("both in", reset(w), trace))
        return out
    }

    /// Depth-bounded search over every interleaving: a state is expanded again only when reached
    /// by a shorter trace, so every state within `depth` events of the seed is checked.
    static func search(_ name: String, _ cfg: Config, from seed: World, prefix: [Ev], depth: Int, maxStates: Int,
                       eventualEvery: Int = 31) -> Report {
        var r = Report(name: name)
        // Keyed by the world itself, not its hash: a hash collision would skip a distinct state.
        var best: [World: Int] = [seed: 0]
        check(seed, cfg, prefix, eventual: true, into: &r)
        r.states = 1
        var path: [Ev] = []
        func visit(_ w: World) {
            if r.truncated { return }
            for e in w.enabled(cfg) {
                var x = w
                x.apply(e, cfg, &r.coverage)
                let d = path.count + 1
                if let old = best[x], old <= d { continue }
                if best[x] == nil { r.states += 1 }
                best[x] = d
                path.append(e)
                // Completion checks on a sample of states (every `eventualEvery`-th new one, by
                // arrival order, so a run is repeatable); the safety checks run on every state.
                let failed = check(x, cfg, prefix + path, eventual: r.states % eventualEvery == 0, into: &r)
                if !failed && d < depth { visit(x) }
                path.removeLast()
                if r.states >= maxStates { r.truncated = true; return }
            }
        }
        visit(seed)
        r.completeDepth = r.truncated ? 0 : depth
        return r
    }

    /// Iterative deepening: searches depth 1, 2, ... up to `maxDepth`, each to completion, and
    /// stops at the first depth whose search hits `maxStates` (or finds a failure). The report is
    /// the deepest complete search, so "every interleaving to depth n" is exact.
    static func deepen(_ name: String, _ cfg: Config, from seed: World, prefix: [Ev], maxDepth: Int,
                       maxStates: Int) -> Report {
        var last: Report?
        for d in 1...maxDepth {
            let r = search(name, cfg, from: seed, prefix: prefix, depth: d, maxStates: maxStates)
            if !r.failures.isEmpty { return r }
            if r.truncated {
                guard var l = last else { return r }
                l.stoppedAt = d
                return l
            }
            last = r
        }
        return last!
    }

    static func walks(_ name: String, _ cfg: Config, from seed: World, prefix: [Ev], walks: Int, length: Int,
                      seed rngSeed: UInt64) -> Report {
        var r = Report(name: name)
        var rng = SplitMix(state: rngSeed)
        for _ in 0..<walks {
            var w = seed
            var trace = prefix
            for _ in 0..<length {
                let evs = w.enabled(cfg)
                guard !evs.isEmpty else { break }
                let e = evs[rng.below(evs.count)]
                w.apply(e, cfg, &r.coverage)
                trace.append(e)
                r.states += 1
                if check(w, cfg, trace, eventual: false, into: &r) { break }
            }
            check(w, cfg, trace, eventual: true, into: &r)
        }
        r.completeDepth = length
        r.walk = true
        return r
    }
}
