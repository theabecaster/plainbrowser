# A simulator perf gate that can block on its own

2026-12-04. Owner: "leave on-device testing for the end, don't make it a show stopper; come up
with a way to test on the simulator properly and accurately so my device isn't so needed."

Decision: until the owner offers the Duo, the perf gate is `scripts/perf-ab.sh <base> [<candidate>]`,
a same-job interleaved A/B on one simulator of one test Mac. `scripts/perf-gate.sh --device` is
unchanged and runs once at the end (the device pass, `docs/device-matrix.md`).

## 1. Why `perf-gate.sh --sim` is noisy

- It compares one run with the previous `sim` row: another commit, another day, often another
  test Mac and another load. A 20% tolerance was still breached by noise (2026-11-27 14:11,
  2026-11-28 13:57: launch, field, last tab and suggest "regressed" at load 220 to 970, and the
  same-host A/B showed nothing).
- One run of five iterations per metric. Run-to-run spread of the sim rows since 2026-11-27
  (coefficient of variation across rows, code changes included): launch 16%, field 13%, last tab
  24%, suggest 27%, link paint 14%, memory 7%, against 1 to 11% for the same metrics on the device.
- The host is shared: two job slots per test Mac, and whatever else runs there (builds, other
  lanes' simulators) lands on the cold-launch metrics most.

### Simulator to device, per metric

No commit has both a sim and a device row, so this compares the medians of the rows since
2026-11-27 (sim n = 6 to 8, device n = 13 to 17; 2026-11-29 `sim-ab` rows for the two gallery
springs, set after 2026-11-28):

| Metric | Sim median | Device median | Sim / device | What drives it |
|---|---|---|---|---|
| Launch | 819 | 273 | 3.0 | CPU, dyld, the test runner's launch: sim much slower and load-sensitive |
| Field | 447 | 236 | 1.9 | same |
| Last tab | 639 | 263 | 2.4 | same, plus an image decode |
| Gallery (2026-11-29 sim-ab) | 317 | 325 | 1.0 | the spring's duration |
| Swipe | 294 | 311 | 0.9 | the spring |
| Gallery tab (2026-11-29 sim-ab) | 302 | 308 | 1.0 | the spring |
| Focus | 476 | 534 | 0.9 | the system keyboard's 0.5 s rise |
| New tab | 487 | 537 | 0.9 | the keyboard |
| Suggest | 7.2 | 4.5 | 1.6 | a database read; a few ms, so noise is large relative to it |
| Link paint | 55.5 | 60 | 0.9 | WebKit's load and paint of a local page |
| Memory | 67.0 | 66.9 | 1.0 | the app process's footprint |

These are medians of different commits on different days, not matched pairs, so they suggest
rather than prove: animation- and keyboard-bound metrics read about the same on both, and
CPU-bound launch metrics read 2 to 3 times the device and move with host load. Two working
hypotheses follow, both unvalidated until the device pass measures one change both ways: a change
to a spring or the keyboard path shows about 1:1, and a CPU regression on the simulator is not a
reliable size for the device's (it can be larger or smaller). The A/B therefore answers only
"did this change make the same build slower", never "what will the device read".

## 2. Method (`scripts/perf-ab.sh`)

- **Same job, both builds.** Base and candidate trees (`git archive`) are built in Release
  (arm64) on the test Mac, each in its own derived data, then measured on one fresh `plain-<lane>-ab-<stamp>`
  simulator (a template clone) in rounds: base then candidate, the order flipped each round (an
  earlier A/B saw whichever ran second 1 to 4 ms slower). A warm-up launch of each build goes
  first and is not counted.
- **One host, held alone.** The A/B picks its test Mac once (`--host mac1|mac2`, or `auto`:
  the most free slots, then the lowest load per core) and stays there for both builds. It enters
  the shared queue like every job (`scripts/lib/plain-remote.zsh`: `/tmp/plain-sim-{1,2}.lock`,
  the priority marks) as two jobs: the builds in one slot, then the rounds holding both of the
  host's slots, so no neighbor job runs while it measures. Since 2026-12-06 it takes the two
  slots together or not at all and waits for them holding neither (at most
  `simAb.quietWaitSeconds`, 40 min, then it refuses with exit 3); before, it held one slot idle
  for up to 40 min while it waited for the other. The measuring conditions are unchanged: both
  builds still run on one simulator of one host that no other queued job shares. Before every run
  the 1-minute load must be under `simAb.maxLoadPerCore` x cores (0.75), waited for at most
  10 min, then it refuses. This Mac and the device are never used. An A/B never splits its builds
  across hosts. Work outside the queue is what the load check is for.
- **Scope and cache (2026-12-06).** By default it measures only what the diff can move
  (`simAb.appCode`, `simAb.launchOnly`, `docs/development.md`): nothing for a diff without app
  code. The base build comes from the host's cache when the same commit was built with the same
  settings, Xcode and SDK. Two Release builds of one commit already differ by about 1.6% in launch
  (section 6), inside the 5% margin, so a cached base is no different from a fresh one.
- **Decision per metric** (`scripts/lib/perf_ab.py`): the round is the unit, since both builds
  ran back to back in it and a slow minute on the host hits both. Each round gives d = median of
  the candidate's iterations - median of the base's. The estimate is the mean d; its 95% interval
  a Student t interval over the rounds (k - 1 degrees of freedom: t = 4.30 at 3 rounds, 2.36 at
  8), with the spread the larger of the rounds' variance and one round's own variance from its
  iterations (bootstrapped), so three rounds that agree by chance cannot fake a tight interval.
  Margin = max(the metric's `slack`, `simAb.minEffect` 5% x base median); 3% was tried first and
  the A/A (section 6) showed it is inside the simulator's noise for the launch metrics.
  Worse: interval above 0 and estimate past the margin. Better: the mirror. Same: the whole
  interval inside +-margin. Otherwise inconclusive: those metrics' tests get more rounds, up to
  `simAb.maxRounds` (8); still inconclusive then, the A/B exits 4. Fewer complete rounds than
  asked (a test failed) is inconclusive too, never "same". A first version used a bootstrap that
  resampled the rounds; with three rounds it gave false "worse" verdicts (Codex review, round 1).
  A Mann-Whitney test was the other option; it asks whether the distributions differ at all, not
  by how much, and ignores the round pairing.
- **Tests that fail**: per test and build. A test the candidate fails and the base passes fails
  the A/B (exit 1); a test the base fails leaves no baseline, so the A/B refuses to judge it
  (exit 4). A test that records no value counts as failed.
- **Time limits**: every build and run has one, and the whole job `simAb.deadlineSeconds` (2.5 h);
  the driver then stops the remote job and deletes its simulator and folder. Each A/B has its own
  folder and simulator (`<lane>-ab-<stamp>`), so two from one lane never collide.
- **Error rates, simulated** (the decision as shipped: 3 rounds, up to 8, margin 5%, 400 trials
  each, a 300 ms metric, iteration noise and an independent per-build per-round shift of the
  sizes given): A/A with 3 ms: 100% same; with 5 ms: 99% same, 0.2% better, 0 worse; with 10 ms:
  1.2% worse, 1.8% better, 60% inconclusive. A true regression, at 5 ms / 10 ms noise: +10 ms
  (3%, under the margin) 16% / 28% worse; +15 ms 66% / 53%; +20 ms 98% / 83%; +30 ms 100%. So a
  false block is about 1% per metric on a noisy metric and none on a quiet one; a change under 5%
  passes by design.
- **Exit codes**: 0 nothing worse, 1 a metric worse (or the candidate failed tests the base
  passed), 2 build or setup failure, 3 host busy (refused), 4 still inconclusive.
- **Output**: a markdown table (base median, candidate median, difference, interval, margin,
  verdict), results in `build/perf-ab/<stamp>/`, and two `sim-ab` rows in `docs/perf-log.md`.

Validation: see section 6.

## 3. Memory

`XCTMemoryMetric`'s physical footprint on the simulator is the app process's own footprint on the
Mac's kernel: the same Swift and UIKit allocations, so the A/B sees a leak or a bigger cache 1:1
(sim 67.0 MB against device 66.9). It cannot say: the jetsam limit and memory pressure (the
simulator never kills or warns for memory), GPU and IOSurface memory as the device's unified
memory counts it, WebKit's content processes' memory (not counted on either), or compressed
memory under pressure. Those stay with the device pass. The 1:1 reading of a change in the app's own allocations is a
hypothesis until the device pass measures one change both ways.

## 4. Network

Today every perf test serves its pages from `TestServer` in the test runner, so the network is
left out on purpose. To test slow or lossy networks without touching any host setting, shape the
traffic per test, inside the test server: a delay before each response (latency), paced chunked
writes (bandwidth), and dropping a set share of connections (loss), set by the test. Real sites
can go through the same server as a proxy for an isolated run (`WKWebsiteDataStore`'s
`proxyConfigurations`, behind a test-only launch argument), still per app. Host-wide tools
(Network Link Conditioner, `dnctl`/`pfctl` dummynet) slow every job on the Mac, so they are not
used; if one were ever the only way, it would run only on a fleet box, match only the test
server's port on `lo0`, and be removed in an `EXIT` trap. Not built yet: no budget needs it.

## 5. What the simulator cannot measure

| Check | Why not | Instead |
|---|---|---|
| Hitch ratios (page scroll, heavy dark page) | `XCTHitchMetric` records nothing on a simulator | Device pass. Not covered meanwhile: a dropped frame can leave an animation's duration unchanged |
| Absolute budgets and the ratchet | Sim CPU and launch differ 1 to 3x from the A-series phone | Device pass (`perf-gate.sh --device`) |
| Thermal and sustained load | The Mac does not throttle like a phone | Device pass, a long session |
| Real touch latency, gesture feel | XCUITest synthesizes events; no digitizer | Device pass, by hand |
| Taptic | No Taptic Engine | `HapticsTests` checks the calls; feel on the device |
| Cellular, radio wake-up, Low Data Mode | The sim shares the Mac's network | Shaping in the test server (section 4); radio on the device |
| ProMotion 120 Hz cadence, both Duo screens | The simulator renders at the Mac's cadence | Device pass |
| Memory pressure, jetsam | No limits on a simulator | Device pass |

## 6. Validation (test Mac 1 and test Mac 2, 2026-12-04)

**A/A, dev against dev** (test Mac 1, both slots held, load 1.8 to 8.9 on 12 cores; 3 rounds of the
11 tests, then 2 more of launch, last tab and swipe; 76 min in all, 5 of them waiting for a slot).
With the first decision (bootstrap, 3% margin): 8 same, 3 inconclusive, none worse. The same
samples through the shipped decision: 10 same, last tab inconclusive (interval -19 to +17 ms
against a 17 ms margin; with 8 rounds it narrows). What the run showed:

- On a quiet test Mac the simulator is steady: gallery, gallery tab, focus, suggest, link paint
  and memory move under 1.5 ms (0.1 to 1%) between rounds; launch, last tab and the bar swipe move
  10 to 15 ms (the swipe's iterations are bimodal, 289 or 305 ms).
- Two builds of the same commit differed by about 8 ms (1.6%) in launch in four rounds of five:
  separate builds are not bit-identical in their timing. A margin under ~3% would read that as a
  regression; hence 5%.
- On a quiet host the simulator's launch (500 ms) is about 1.9x the device's (273), field (237)
  about 1.0x: the 3x of the logged sim rows was mostly host load.

**A/A with the shipped script** (test Mac 2, dev 6a68f25c against itself, load 2.5 to 7.5 on 10
cores; 3 rounds of all 11 tests, then extra rounds for launch and last tab (5 in all) and the
swipe (6); 91 min, about 12 of them waiting for the other slot and the load): **same on all 11
metrics**, exit 0, logged as two `sim-ab` rows. Widest intervals: launch -27 to +33 ms against a
35 ms margin, last tab -20 to +11 against 25. The hosts read differently (launch 691 ms on test Mac 2
against 500 on test Mac 1, memory 52 against 65 MB), which is why an A/B never mixes hosts and never
compares with another A/B's numbers.

**Injected delay** (test Mac 2; a throwaway branch sleeping 15 ms before the local suggestions; 3
rounds of the suggestions and gallery tests; 32 min, 15 of them waiting for the other slot and
for the load to settle): suggestions **worse**, +12.1 ms (4.9 to 17.5 ms), interval +10.6 to
+13.5, in all three rounds; gallery **same** (+0.1 ms, interval -0.2 to +0.4); exit 1. The branch
is deleted.

**Run time**: builds 1 to 2 min each (the base none on a cache hit); one round of all 11 tests
about 10 min per build, so an A/B of every metric is about 70 to 80 min, more when metrics need
extra rounds. Since 2026-12-06 it runs only the metrics the diff can move, and none for a diff
without app code; `--tests` narrows it by hand (two tests: about 20 min).
