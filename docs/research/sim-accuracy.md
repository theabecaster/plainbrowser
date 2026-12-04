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

So: animation- and keyboard-bound metrics read about the same on both (a change there shows 1:1);
CPU-bound launch metrics read 2 to 3 times the device and move with host load, so only a
same-job comparison can see a regression in them, and a sim difference overstates the device's by
up to that factor (a margin in sim ms is conservative for the device).

## 2. Method (`scripts/perf-ab.sh`)

- **Same job, both builds.** Base and candidate trees (`git archive`) are built in Release
  (arm64) on the test Mac, each in its own derived data, then measured on one fresh `plain-*-ab-duo`
  simulator (a template clone) in rounds: base then candidate, the order flipped each round (an
  earlier A/B saw whichever ran second 1 to 4 ms slower). A warm-up launch of each build goes
  first and is not counted.
- **One host, held alone.** The A/B picks its test Mac once (`--host m6desk|macdesk`, or `auto`:
  the most free slots, then the lowest load per core) and stays there for both builds. It enters
  the shared queue like every job (`/tmp/plain-sim-{1,2}.lock`, the priority marks), builds in one
  slot, then takes the host's other slot too before measuring, so no neighbor job runs while it
  measures. It waits for that slot at most `simAb.quietWaitSeconds` (40 min), then refuses
  (exit 3). One A/B per host at a time (`/tmp/plain-perf-ab.lock`), so two A/Bs never hold one
  slot each and wait on each other. Before every run the 1-minute load must be under
  `simAb.maxLoadPerCore` x cores (0.75), waited for at most 10 min, then it refuses. This Mac and
  the device are never used.
- **Decision per metric** (`scripts/lib/perf_ab.py`): difference = median(candidate) -
  median(base) over every iteration of every round. A 95% interval from a two-level bootstrap
  that keeps rounds paired (resample rounds, then iterations within each), so a slow minute on the
  host, which hits both builds of a round, widens the interval instead of faking a difference.
  Margin = max(the metric's `slack`, `simAb.minEffect` 3% x base median).
  Worse: interval above 0 and difference past the margin. Better: the mirror. Same: the whole
  interval inside +-margin. Otherwise inconclusive: those metrics' tests get more rounds, up to
  `simAb.maxRounds` (5), then the A/B exits 4. A Mann-Whitney test was the alternative; it tests
  whether the distributions differ at all, not by how much, and ignores the round pairing.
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
memory under pressure. Those stay with the device pass.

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
| Hitch ratios (page scroll, heavy dark page) | `XCTHitchMetric` records nothing on a simulator | Device pass. Meanwhile main-thread work per frame shows in the A/B's swipe and gallery times |
| Absolute budgets and the ratchet | Sim CPU and launch differ 1 to 3x from the A-series phone | Device pass (`perf-gate.sh --device`) |
| Thermal and sustained load | The Mac does not throttle like a phone | Device pass, a long session |
| Real touch latency, gesture feel | XCUITest synthesizes events; no digitizer | Device pass, by hand |
| Taptic | No Taptic Engine | `HapticsTests` checks the calls; feel on the device |
| Cellular, radio wake-up, Low Data Mode | The sim shares the Mac's network | Shaping in the test server (section 4); radio on the device |
| ProMotion 120 Hz cadence, both Duo screens | The simulator renders at the Mac's cadence | Device pass |
| Memory pressure, jetsam | No limits on a simulator | Device pass |

## 6. Validation

To fill in from the runs.
