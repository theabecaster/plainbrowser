# Perf log

One row per perf-gate run (`scripts/perf-gate.sh`), appended by the script. Values are the
median of each test's iterations. SHA ends in `-dirty` when the tree had uncommitted changes.

- `sim` rows came from a per-lane `plain-perf-duo` simulator earlier, and from 2026-12-12 on come from the claimed set's iPhone Duo (new baseline). They track trends only: they are not
  comparable to the device budgets, and XCUITest automation inflates launch times there
  (main → focused field is ~0.2–0.4 s outside the test harness, ~2 s inside it).
- `device` rows come from the phone and are held to `perf/budgets.json`.
- `sim-ab` rows are a pair from an interleaved A/B on one simulator (base, then the change),
  with only the tests that were run; the gate does not read them.
  Since 2026-12-04 `scripts/perf-ab.sh` writes them: the pooled median of every round's
  iterations, the verdicts in the result cell (docs/research/sim-accuracy.md).

Columns: launch = cold launch until responsive (ms), field = `main` to search field focused (ms),
hitch = page scroll hitch ratio (ms/s), gallery = tabs button to gallery settled (`gallery.show`, ms),
swipe = bar swipe to page settled (`tab.swipe`, ms), last tab = cold launch with a last tab until its
picture and resting bar are on screen (`launch.firstFrame`, ms). Rows before the M2 shell wiring have
neither gallery nor swipe; rows before 2026-11-27 have no last tab. Since 2026-11-27 launch and field
start from an empty test store (no tab), as a last tab now opens without the search field.

Since the perf program (2026-11-27): focus = tap on the address pill until the keyboard rests
under the focused field (`urlBar.ready`, ms), suggest = one keystroke until its local suggestions
show (`search.suggestions`, ms), link paint = a link tap until the next local page's first
contentful paint, measured by the pages (ms), gallery tab = a gallery card tapped until its page
rests (`gallery.openTab`, ms), new tab = New Tab until the keyboard rests under its field
(`tab.newReady`, ms), memory = the app's footprint with ten tabs, after the gallery showed them
(MB; WebKit's processes not counted), heavy hitch = hitch ratio scrolling a large page darkened by
dark pages (ms/s, device only). Since 2026-12-09: sheet drag hitch = hitch ratio dragging the signed-out
sign-in sheet down and back with the email keyboard up (ms/s, device only). Older rows have the result where these columns begin. The gate
reads columns by header name, and its ratchet compares device rows against the best of the last 5
passing device rows (perf/budgets.json, docs/research/perf-goals.md).

Since 2026-12-01: os = the iOS version and build the row ran on (the device's, or the simulator
runtime's). The ratchet and the simulator check compare only rows of the same build, so an OS
update starts a fresh baseline; rows from before the column take no part. Why: eb5ddec measured
225.4 ms launch on 2026-11-27 and 271.9 ms on the same Duo on 2026-12-01 (iOS 27.3), and every
change failed the ratchet for the OS's cost (docs/decisions.md, "Launch: the first-frame trims,
and a ratchet per OS build").

Note, M2 shell wiring rows (2026-11-26 15:12–15:23): machine load average 70–130 on 14 cores (other
lanes building), so these are noise. Launch reported no measurement in two of three runs; the bar
swipe (`tab.swipe`) recorded no XCTOSSignpostMetric value in any run (the swipe UI tests pass), to
investigate before relying on it. Gallery ends at the spring settle (see perf/budgets.json).

Note, launch lane rows (2026-11-27 02:28 before, 10:30 after): load average 12 rising to 300 during
the first run and 7 to 60 during the second (other lanes' simulators), so launch moves within noise.
Simulator signposts in the after build: the last tab's picture finished decoding 25–33 ms after the
scene connected, hundreds of ms before the first frame, so the first frame never waited for it.

Note, perf program row (2026-11-27 14:11): the first with every new column, at load average
800–970 (other lanes), so launch and last tab "regressed" within noise. The one failing test,
`testNewTabToSearchField`, timed out waiting 10 s for its page under that load (the wait is 20 s
since, and it passes alone). Gallery tab reads ~1.5 s against ~0.6 s for the gallery's open:
`gallery.openTab` seems to end at Core Animation's completion rather than the visual settle.

Note, top-frame perf follow-up (2026-12-06, perf-top-frame; docs/decisions.md, "The costs of
that change"): measured outside the gate, on one iPhone Duo simulator (iOS 27.2) of test Mac 1, by a
scratch harness. Format-1 to format-2 launch with a restored tab (5 rounds after a warm-up, load
under 8): every list in at 4285 ms after `main` against 4829 on dev (6 compiles, not 7); the
restored tab attaches when the priority list has compiled, the same on both (1041 and 1031 ms;
the wait is the priority compile, about 0.72 s). Warm launch into the restored tab (signposts,
medians): first frame 312 ms before the top-frame change (45ca907e), 252 on dev, 242 with the
fixes; restored page committed 952, 894, 822 ms. Six local pages in six tabs (UI test, load
25–60): `nav.commit` medians 7.9, 10.4, 6.8 ms and `nav.finish` 24.6, 37.4, 30.3 ms (n = 21
each); app plus WebKit memory 837.4, 830.6, 837.5 MB. Main-thread parse per list
(`compileTimePerList`): 7.5–37.6 ms on an idle host, 13–52 ms on a loaded one.

| Date | SHA | Target | Launch ms | Field ms | Hitch ms/s | Gallery ms | Swipe ms | Last tab ms | Focus ms | Suggest ms | Link paint ms | Gallery tab ms | Close ms | Card close ms | New tab ms | Memory MB | Heavy hitch ms/s | Sheet drag hitch ms/s | Collapse hitch ms/s | Chat hitch ms/s | Close hitch ms/s | Card close hitch ms/s | OS | Result |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 2026-11-26 05:23 | 9b9ba4e | sim | 3353.9 | 2064.4 | n/a | pass |
| 2026-11-26 06:16 | 6ba5947 | sim | 3578.5 | 2035.5 | n/a | pass |
| 2026-11-26 06:33 | 2c966cc | sim | 3529.1 | 1851.1 | n/a | pass |
| 2026-11-26 07:13 | 34cc71f | sim | 3461.8 | 1880.7 | n/a | pass |
| 2026-11-26 12:10 | f556baf | sim | 3578.0 | 2045.0 | n/a | pass |
| 2026-11-26 12:26 | 77d08f4 | sim | 3570.7 | 507.9 | n/a | pass |
| 2026-11-26 13:01 | 2d4189d | sim | 3257.5 | 491.5 | n/a | pass |
| 2026-11-26 15:12 | 448bd31 | sim | — | 436.3 | n/a | 1481.8 | — | FAIL |
| 2026-11-26 15:17 | 2ced874 | sim | 3271.3 | 441 | n/a | 1480.7 | — | FAIL |
| 2026-11-26 15:23 | ebab6bf | sim | — | 447.6 | n/a | 1482.9 | — | FAIL |
| 2026-11-26 23:26 | 32eecbe | device | — | 219.4 | 0 | 984.1 | — | FAIL |
| 2026-11-27 00:46 | 503cd9a | device | 246.6 | 224.8 | 0 | 559.6 | 1090.5 | FAIL |
| 2026-11-27 02:28 | 9560a3b | sim | 751.9 | 492.9 | n/a | 556.1 | 307.4 | pass |
| 2026-11-27 10:30 | ad4b8f6 | sim | 803.8 | 424.7 | n/a | 553.8 | 309.7 | 618.1 | pass |
| 2026-11-27 11:21 | d9da72b | device | — | — | — | — | — | — | FAIL |
| 2026-11-27 11:25 | d9da72b | device | — | — | 0 | 690.5 | 528.7 | 223.9 | FAIL |
| 2026-11-27 11:52 | 5788977 | device | 225.4 | 198.1 | 0 | — | — | 214.3 | FAIL |
| 2026-11-27 12:00 | 6c1231f | device | 225.4 | 198.1 | 0 | 680 | 526 | 214.3 | pass (gallery/swipe rerun alone after a notification interrupted them) |
| 2026-11-27 14:11 | 5094071 | sim | 968.3 | 507.2 | n/a | 583.7 | 329.3 | 889.3 | 468.3 | 9.3 | 56 | 1489.9 | n/a | n/a | 531.3 | 72 | n/a | FAIL |
| 2026-11-27 20:30 | eb5ddec | device | 235.5 | 212.3 | 0 | 574.3 | 313.3 | 218 | 533.4 | 11.7 | — | 555.3 | n/a | n/a | 536.3 | 72.7 | 0 | FAIL |
| 2026-11-27 23:21 | 75d1fa6 | sim | 833.2 | 456.2 | n/a | 482.9 | 292.7 | 643.1 | 507.3 | 9.1 | 65 | 498.9 | n/a | n/a | 484.4 | 67.2 | n/a | pass (new-tab lane, before the search-sheet rebase; dev before it on the same host: new tab 549.8, its run FAIL on tests) |
| 2026-11-27 21:44 | eea68b6 | sim | 732.7 | 398.8 | n/a | 482.9 | 292.3 | 479.9 | 517.2 | 7.9 | 73 | 487.9 | n/a | n/a | 500 | 71.3 | n/a | FAIL (perf pass 2 baseline on the test Mac, load 11–69; link paint +20% is noise) |
| 2026-11-27 23:27 | bed7c69 | sim | 639.4 | 316 | n/a | 483 | 294.6 | 386.6 | 484.2 | 3.8 | 55 | 518.1 | n/a | n/a | 465.7 | 58.5 | n/a | pass (perf pass 2, same test Mac, load 4–63) |
| 2026-11-28 13:57 | 9452820 | sim | 934.1 | 458.8 | n/a | 483 | 278.8 | 658.1 | 468 | 6 | 50 | 503.1 | n/a | n/a | 486.5 | 66.6 | n/a | FAIL (bounded suggestion query, test Mac 2 at load ~220 from other lanes; launch, field, last tab and suggest past 20% of the previous sim row; the same-host interleaved A/B shows no regression, docs/research/perf-pass-3.md section 7) |
| 2026-11-28 00:02 | 688f437 | sim-ipad | 737.7 | 875.5 | n/a | 599.8 | 335.1 | 509.1 | 568.9 | 13.8 | 54 | 665.2 | n/a | n/a | 532.7 | — | n/a | FAIL (first iPad Pro 13-inch simulator row, test Mac at load 30+; the memory test recorded nothing; launch-to-field RSD 75%) |
| 2026-11-28 20:10 | fc519cd | sim-ab | — | — | n/a | — | — | — | — | — | 55 | — | n/a | n/a | — | 68.1 | n/a | A/B base (dev) for page appearance both ways: two tests only, interleaved A B A B A B with the row below on one test Mac, median of three rounds' medians (link paint 326, 52, 55; memory 68.1, 68.2, 62.7); load 119 falling to 5 |
| 2026-11-28 20:10 | 4739180 | sim-ab | — | — | n/a | — | — | — | — | — | 54 | — | n/a | n/a | — | 67.9 | n/a | pass (page appearance both ways, A/B against the row above: link paint 57, 50, 54; memory 67.9, 68.1, 67.6; no regression, docs/research/notes.md "Page appearance, both ways") |
| 2026-11-28 20:35 | e27d524 | sim | 1101 | 438.4 | n/a | 483.3 | 287.7 | 639 | 468.1 | 6.4 | 51 | 502.1 | n/a | n/a | 487.9 | 66.8 | n/a | pass (B2 engine; test Mac at load 48–145) |
| 2026-11-28 23:50 | 5373f31 | sim-ab | — | — | n/a | — | — | — | — | — | 56 | — | n/a | n/a | — | 68.5 | n/a | A/B base (dev) for page appearance polish B7: two tests only, interleaved with the row below, three rounds, the change first in each round, on one test Mac at load 11 to 54 (link paint 61, 56, 55; memory 68.5, 68.8, 68.4). An earlier run with the base first, load 215 falling to 5: link paint 51, 53, 54; memory 55.5, 56.1, 68.6 |
| 2026-11-28 23:50 | 6a551ce | sim-ab | — | — | n/a | — | — | — | — | — | 57 | — | n/a | n/a | — | 68.5 | n/a | pass (page appearance polish B7, A/B against the row above: link paint 57, 66, 51; memory 68.7, 68.5, 68.5. The earlier run, base first: link paint 53, 54, 55; memory 55.7, 55.6, 61.2. Whichever side runs second in a round is 1 to 4 ms slower in five rounds of six; no regression) |
| 2026-11-29 20:40 | 0a9f59c | sim-ab | — | — | n/a | 316.6 | — | 410 | — | — | — | 303.4 | n/a | n/a | — | — | n/a | A/B base (dev) for the empty-tab gaps lane: iPhone 17 simulator, three tests, interleaved with the row below on one test Mac, medians of rounds (gallery 316.3, 316.6, 316.7; gallery tab 305.7, 300.5, 303.4; last tab 425, 344, 410, then four last-tab rounds with the order alternating: 417, 399, 450, 394) |
| 2026-11-29 20:40 | bfe8bfe | sim-ab | — | — | n/a | 316.9 | — | 395 | — | — | — | 301.5 | n/a | n/a | — | — | n/a | pass (empty-tab cards drawn at rest, Show All Tabs key over the field; gallery 317.0, 316.9, 316.5; gallery tab 301.5, 301.9, 301.3; last tab at load under 10: 363, 347, 420, 428; two rounds at load 27 and 36 read 665 and 727, and one at load 22 read 582, noise from other lanes) |
| 2026-11-29 21:30 | 0a9f59c | sim-ab | — | — | n/a | — | 303.6 | — | — | — | — | — | n/a | n/a | — | — | n/a | A/B base (dev) for the chrome gaps lane: iPhone 17 simulator, three interleaved rounds of five on one test Mac, means: bar swipe settle 303.6, hand-off 21.2; page scroll (drag and deceleration) 2557.5. iPad Pro 13" landscape: bar swipe settle 436.9, hand-off 21.5; `StripCollapseTests/testCollapsePerf` drag and deceleration 1674.5, `toolbar.scrollStep` 0.056 |
| 2026-11-29 21:30 | 8f3d903 | sim-ab | — | — | n/a | — | 304.6 | — | — | — | — | — | n/a | n/a | — | — | n/a | pass (chrome gaps: strip release spring, pull lands at the top, address handoff, glyph floor, VoiceOver row, status ground; bar swipe settle 304.6, hand-off 22.0 (per-round means 17.9–25.6 against 19.5–23.9: noise); page scroll 2566.3. iPad: settle 437.3, hand-off 22.1; collapse drag 1667.1, `toolbar.scrollStep` 0.053) |
| 2026-11-30 22:29 | 6667b588 | device | 274.6 | 238.8 | 0 | 324.4 | 311 | 275.7 | 551.7 | 11 | 58 | 306.4 | n/a | n/a | 540.1 | 68.3 | 0 | FAIL |
| 2026-12-01 03:49 | a739111f | device | 273.2 | 253.2 | 0 | 332.5 | 312.7 | 273.1 | 533.9 | 4.6 | 59 | 311.8 | n/a | n/a | 539.9 | 68 | 0 | FAIL |
| 2026-12-01 23:38 | 302bdf49 | device | 281.3 | 243.3 | 0 | 324.8 | 310.8 | 263.2 | 533 | 4.6 | 63 | 310.3 | n/a | n/a | 532.8 | 66.9 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-02 10:23 | 29c82bf5 | device | — | — | — | — | — | — | — | — | — | — | n/a | n/a | — | — | — | iOS 27.3 (24C5049f) | FAIL |
| 2026-12-02 11:12 | 29c82bf5 | device | 287.1 | 238.6 | 0 | 324.6 | 311.2 | 303.2 | 534.2 | 4.8 | 62 | 307.5 | n/a | n/a | 528.7 | 65.3 | 0 | iOS 27.3 (24C5049f) | FAIL |
| 2026-12-02 11:26 | 29c82bf5 | device | 296.5 | 242 | 0 | 325 | 311.4 | 269.6 | 549.3 | 4.1 | 64 | 307.8 | n/a | n/a | 536.8 | — | 0 | iOS 27.3 (24C5049f) | FAIL |
| 2026-12-02 15:30 | 58ae3ec0 | device | 283.5 | 235.6 | 0 | 323.9 | 311.2 | 270.5 | 534.1 | 4.4 | 64 | 308.4 | n/a | n/a | 536.2 | 65.2 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-02 22:15 | 0fcdbff4 | device | 262 | 224.1 | 0 | 332.8 | 308.1 | 260.5 | 534.3 | 4 | 60 | 313.4 | n/a | n/a | 536.8 | 69 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-03 00:21 | 2c0aab7b | device | 276.4 | 237.2 | 0 | 324.7 | 310.8 | 272.8 | 532.9 | 4.6 | 60 | 310.4 | n/a | n/a | 535.6 | 66.2 | 0 | iOS 27.3 (24C5049f) | FAIL |
| 2026-12-03 08:29 | b216090c | device | 275.7 | 239.8 | 0 | 324.5 | 311.5 | 280.5 | 550.4 | 3.9 | 62 | 311.5 | n/a | n/a | 536.1 | 64.6 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-03 16:56 | c31caa77 | device | 285.8 | 237.9 | 0 | 324.7 | 309.4 | 269.2 | 550.5 | 4.9 | 59 | 307.6 | n/a | n/a | 536.9 | 69.9 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-03 21:57 | d886f75e | device | 213 | 175.7 | 0 | 324.3 | 311.8 | 217.2 | 533.5 | 4.2 | 60 | 307.5 | n/a | n/a | 552.3 | 65.6 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-03 23:15 | 9089eb0d | device | 215.6 | 185.5 | 0 | 324.8 | 309.9 | 221.3 | 549.1 | 4.5 | 62 | 308 | n/a | n/a | 536.8 | 66.5 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-04 13:55 | 5f524028 | device | 211.7 | 182.5 | 0 | 324 | 310.5 | 221.6 | 550.3 | 4.1 | 59 | 307.5 | n/a | n/a | 545.8 | 68.6 | 0 | iOS 27.3 (24C5049f) | pass |
| 2026-12-04 19:15 | 8b89379 | sim | 748.7 | 330.3 | n/a | 299.8 | 292.3 | 561.3 | 487 | 4.7 | 52 | 301.6 | n/a | n/a | 487 | 52.5 | n/a | iOS 27.2 (24B91016s) | pass |
| 2026-12-04 20:55 | 6a68f25c | sim-ab | 691.4 | 311.7 | n/a | 299.8 | 298.9 | 493.7 | 468.4 | 5 | 53 | 302.1 | n/a | n/a | 482.1 | 52.2 | n/a | iOS 27.2 (24B91016s) | A/B base for 6a68f25c (scripts/perf-ab.sh, 6 rounds on one test Mac, load 2.50-7.49) |
| 2026-12-04 20:55 | 6a68f25c | sim-ab | 696.5 | 312.3 | n/a | 299.8 | 291.5 | 490 | 468.9 | 4.5 | 54 | 302.6 | n/a | n/a | 479.8 | 52.2 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 6 rounds on one test Mac, load 2.50-7.49) |
| 2026-12-04 22:32 | e9615190 | device | 240.5 | 189.1 | 0 | 324.4 | 310.3 | 245.3 | 526.2 | 4.2 | 58 | 310 | n/a | n/a | 521.2 | 69.4 | 0 | iOS 27.3 (24C5049f) | FAIL |
| 2026-12-04 23:05 | e9615190 | sim-ab | 516.5 | 247.1 | n/a | — | — | 356.1 | — | — | 50 | — | n/a | n/a | — | — | n/a | iOS 27.2 (24B91016s) | A/B base for aee5f94d (scripts/perf-ab.sh, 5 rounds on one test Mac, load 4.35-8.02) |
| 2026-12-04 23:05 | aee5f94d | sim-ab | 513 | 242.6 | n/a | — | — | 353.2 | — | — | 50 | — | n/a | n/a | — | — | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 4.35-8.02) |
| 2026-12-04 23:56 | ef5b3ef7 | device | 230.4 | 188.9 | 0 | 324.5 | 310.4 | 239.2 | 549.5 | 4.5 | 59 | 308.9 | n/a | n/a | 537 | 70.1 | 0 | iOS 27.3 (24C5049f) | FAIL |
| 2026-12-05 20:32 | a4ac2303 | sim-ab | 721.4 | 312.6 | n/a | 299.8 | 301.6 | 505.3 | 468.8 | 5.6 | 54 | 302.2 | n/a | n/a | 478.3 | 52.6 | n/a | iOS 27.2 (24B91016s) | A/B base for c4dfeab3 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 1.82-7.33) |
| 2026-12-05 20:32 | c4dfeab3 | sim-ab | 717.9 | 315.7 | n/a | 299.8 | 300.2 | 500.4 | 468.5 | 5 | 54 | 301.9 | n/a | n/a | 484 | 51.9 | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 1.82-7.33; inconclusive: launchMs, memoryMB) |
| 2026-12-05 21:24 | a4ac2303 | sim-ab | 710.8 | — | n/a | — | — | — | — | — | — | — | n/a | n/a | — | 52.2 | n/a | iOS 27.2 (24B91016s) | A/B base for aead97e2 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 3.54-7.28) |
| 2026-12-05 21:24 | aead97e2 | sim-ab | 708.3 | — | n/a | — | — | — | — | — | — | — | n/a | n/a | — | 51.9 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 8 rounds on one test Mac, load 3.54-7.28) |
| 2026-12-06 04:16 | d1174c64 | sim-ab | 495.4 | 235.3 | n/a | 300.1 | 303.4 | 346.1 | 453.1 | 4.1 | 49 | 304.2 | n/a | n/a | 455.6 | 64.7 | n/a | iOS 27.2 (24B91016s) | A/B base for 1dbff2e1 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 1.85-8.24) |
| 2026-12-06 04:16 | 1dbff2e1 | sim-ab | 491.7 | 235.2 | n/a | 300 | 298.9 | 340.1 | 452.8 | 3.8 | 49 | 303.6 | n/a | n/a | 454.9 | 64.9 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 8 rounds on one test Mac, load 1.85-8.24) |
| 2026-12-06 15:21 | f891ff3d | sim-ab | 727.4 | 320 | n/a | 299.7 | 300.2 | 506.4 | 468.6 | 5.4 | 56 | 301 | n/a | n/a | 476.9 | 52.3 | n/a | iOS 27.2 (24B91016s) | A/B base for 5a6f5179 (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.48-6.97) |
| 2026-12-06 15:21 | 5a6f5179 | sim-ab | 715.8 | 317.7 | n/a | 299.7 | 301.3 | 505.9 | 468.2 | 5.9 | 56 | 300.5 | n/a | n/a | 482.3 | 52 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.48-6.97) |
| 2026-12-06 19:35 | 7d24ded3 | sim-ab | 495.9 | 236.2 | n/a | 300 | 303.4 | 343 | 452.7 | 4 | 50 | 303.7 | n/a | n/a | 455.4 | 64.6 | n/a | iOS 27.2 (24B91016s) | A/B base for 175ee343 (scripts/perf-ab.sh, 5 rounds on one test Mac, load 2.97-8.59) |
| 2026-12-06 19:35 | 175ee343 | sim-ab | 496.3 | 242.9 | n/a | 300.1 | 302.4 | 346.7 | 452.9 | 4.1 | 51 | 303.7 | n/a | n/a | 456.3 | 65.4 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 2.97-8.59) |
| 2026-12-06 23:15 | 7d24ded3 | sim-ab | 488 | 232.4 | n/a | 300 | 299.4 | 337.8 | 453.1 | 3.6 | 50 | 303.5 | n/a | n/a | 455.5 | 64.5 | n/a | iOS 27.2 (24B91016s) | A/B base for b5bb0dc2 (scripts/perf-ab.sh, 5 rounds on one test Mac, load 2.71-8.00) |
| 2026-12-06 23:15 | b5bb0dc2 | sim-ab | 492.6 | 239.3 | n/a | 300.1 | 301.4 | 344.6 | 453.2 | 3.7 | 50 | 303.6 | n/a | n/a | 455.6 | 65.8 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 2.71-8.00) |
| 2026-12-07 00:59 | e25c1fed | sim-ab | 698.3 | 320.1 | n/a | — | — | 496.5 | — | — | — | — | n/a | n/a | — | — | n/a | iOS 27.2 (24B91016s) | A/B base for 8d065c3b (scripts/perf-ab.sh, 5 rounds on one test Mac, load 3.34-7.25) |
| 2026-12-07 00:59 | 8d065c3b | sim-ab | 696.9 | 321.5 | n/a | — | — | 498.1 | — | — | — | — | n/a | n/a | — | — | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 3.34-7.25) |
| 2026-12-07 04:10 | 90f2b3be | sim-ab | 494.1 | 242.7 | n/a | 300.1 | 304.8 | 344.7 | 452.8 | 3.6 | 50 | 304 | n/a | n/a | 455.9 | 65.4 | n/a | iOS 27.2 (24B91016s) | A/B base for 0c2fdf72 (scripts/perf-ab.sh, 3 rounds on one test Mac, load 1.92-8.83; the bar swipe again alone, 8 rounds, load 3.18-8.46) |
| 2026-12-07 04:10 | 0c2fdf72 | sim-ab | 494.6 | 240.2 | n/a | 300.2 | 299.5 | 345.8 | 452.3 | 3.9 | 50 | 304.4 | n/a | n/a | 458 | 65.5 | n/a | iOS 27.2 (24B91016s) | pass (notification crash hotfix; every metric same; the bar swipe inconclusive in 3 rounds, same in 8) |
| 2026-12-07 06:33 | f148b8da | sim-ab | 497.2 | 244.2 | n/a | 300.1 | 304.4 | 347.5 | 453 | 3.7 | 49 | 303.8 | n/a | n/a | 454.8 | 65.6 | n/a | iOS 27.2 (24B91016s) | A/B base for 38aab655 (scripts/perf-ab.sh, 5 rounds on one test Mac, load 2.67-7.79) |
| 2026-12-07 06:33 | 38aab655 | sim-ab | 496.7 | 241.1 | n/a | 300.1 | 299.1 | 350.8 | 452.9 | 3.7 | 49 | 303 | n/a | n/a | 455.8 | 66.2 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 2.67-7.79) |
| 2026-12-07 06:18 | 90f2b3be | sim-ab | 719.5 | 325.2 | n/a | 299.7 | 292.5 | 504.8 | 468.5 | 6.1 | 54 | 301.6 | n/a | n/a | 482.4 | 52.9 | n/a | iOS 27.2 (24B91016s) | A/B base for 0dfbfcf3 (scripts/perf-ab.sh on test Mac 2, 3 rounds, up to 8, load 2.43-6.88; the field and memory tests again alone, 8 rounds, load 2.14-7.43) |
| 2026-12-07 06:18 | 0dfbfcf3 | sim-ab | 710.8 | 324.4 | n/a | 299.6 | 299.9 | 512.7 | 468.1 | 6.2 | 56 | 301.1 | n/a | n/a | 484.4 | 52.2 | n/a | iOS 27.2 (24B91016s) | pass (re-download after relaunch fix; every metric same; field and memory inconclusive in the first run, both leaning faster, same in 8 rounds alone) |
| 2026-12-07 08:45 | 8b8633ba | sim-ab | 498.4 | 243.2 | n/a | 300.1 | 303.9 | 349.8 | 452.2 | 3.7 | 50 | 303.9 | n/a | n/a | 456.4 | 66 | n/a | iOS 27.2 (24B91016s) | A/B base for 9caf64ee (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.75-8.02) |
| 2026-12-07 08:45 | 9caf64ee | sim-ab | 493.5 | 242.8 | n/a | 300.1 | 304.6 | 348 | 452.9 | 3.7 | 49 | 304.2 | n/a | n/a | 455 | 66.2 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.75-8.02) |
| 2026-12-07 13:28 | 4d58aaa3 | sim-ab | 744.6 | 336.8 | n/a | 299.6 | 291.5 | 529.9 | 468.2 | 5.7 | 55 | 301.1 | n/a | n/a | 482.4 | 53 | n/a | iOS 27.2 (24B91016s) | A/B base for 9503861a (scripts/perf-ab.sh on test Mac 2, 3 rounds, up to 6, load 2.94-7.39) |
| 2026-12-07 13:28 | 9503861a | sim-ab | 737.3 | 334.8 | n/a | 299.6 | 292.7 | 526 | 468.4 | 5.8 | 57 | 301 | n/a | n/a | 484 | 53.3 | n/a | iOS 27.2 (24B91016s) | pass (re-download follow-up: kept page for background save, close and discard mid-navigation; every metric same) |
| 2026-12-07 16:06 | 4d58aaa3 | sim-ab | 504.5 | 244.7 | n/a | 300.1 | 298.7 | 348.5 | 451.7 | 4.4 | 50 | 303.9 | n/a | n/a | 453.8 | 66.1 | n/a | iOS 27.2 (24B91016s) | A/B base for 4309be78 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.04-8.71) |
| 2026-12-07 16:06 | 4309be78 | sim-ab | 498.3 | 244.6 | n/a | 300 | 303 | 348.7 | 453.1 | 4.2 | 50 | 304.1 | n/a | n/a | 456.8 | 65.7 | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 2.04-8.71; inconclusive: memoryMB) |
| 2026-12-07 17:28 | ba3dfd42 | sim-ab | 498.8 | 245.2 | n/a | 300.2 | 303.8 | 349.9 | 452.9 | 4.2 | 50 | 304 | n/a | n/a | 456.1 | 65.9 | n/a | iOS 27.2 (24B91016s) | A/B base for 36c325aa (scripts/perf-ab.sh, 6 rounds on one test Mac, load 1.71-7.55) |
| 2026-12-07 17:28 | 36c325aa | sim-ab | 504.9 | 244.4 | n/a | 300.1 | 301.5 | 348.6 | 452.8 | 4.1 | 50 | 303.6 | n/a | n/a | 455.8 | 66 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 6 rounds on one test Mac, load 1.71-7.55) |
| 2026-12-07 20:34 | ba3dfd42 | sim-ab | 496.6 | 244.6 | n/a | 300 | 304.5 | 353.5 | 452.9 | 3.7 | 50 | 303.5 | n/a | n/a | 458.6 | 65.9 | n/a | iOS 27.2 (24B91016s) | A/B base for 75a642f7 (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.10-7.76) |
| 2026-12-07 20:34 | 75a642f7 | sim-ab | 564.9 | 269.1 | n/a | 300 | 305.4 | 406.1 | 453.2 | 3.9 | 50 | 303.2 | n/a | n/a | 455.7 | 69.9 | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 7 rounds on one test Mac, load 2.10-7.76; worse: launchMs, searchFieldMs, lastTabMs, memoryMB) |
| 2026-12-08 00:06 | ba3dfd42 | sim-ab | 498.6 | 246.8 | n/a | 299.9 | 303.6 | 348.4 | 452.5 | 3.7 | 50 | 305.2 | n/a | n/a | 455.2 | 66.5 | n/a | iOS 27.2 (24B91016s) | A/B base for e14d36f5 (scripts/perf-ab.sh, 5 rounds on one test Mac, load 2.14-8.64) |
| 2026-12-08 00:06 | e14d36f5 | sim-ab | 500.8 | 244.5 | n/a | 299.9 | 304.1 | 351.9 | 453 | 3.9 | 50 | 305.9 | n/a | n/a | 455.9 | 66.5 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 2.14-8.64) |
| 2026-12-08 02:34 | ba3dfd42 | sim-ab | 502.4 | 245.4 | n/a | 300 | 303.9 | 348.8 | 452.2 | 3.6 | 50 | 305.4 | n/a | n/a | 454.8 | 66 | n/a | iOS 27.2 (24B91016s) | A/B base for 374985b7 (scripts/perf-ab.sh, 5 rounds on one test Mac, load 1.92-8.41) |
| 2026-12-08 02:34 | 374985b7 | sim-ab | 500.3 | 244.8 | n/a | 300.2 | 304 | 349.6 | 452.8 | 4.3 | 50 | 305.5 | n/a | n/a | 454.4 | 66.4 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 1.92-8.41) |
| 2026-12-08 03:46 | ba3dfd42 | sim-ab | 498.6 | 243.9 | n/a | 300 | 303.8 | 349.2 | 452.9 | 4.1 | 49 | 304.9 | n/a | n/a | 456.8 | 66 | n/a | iOS 27.2 (24B91016s) | A/B base for 6f7b1a13 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.05-8.90) |
| 2026-12-08 03:46 | 6f7b1a13 | sim-ab | 498.6 | 244.5 | n/a | 300 | 302.5 | 349.9 | 452.9 | 4.2 | 50 | 305.9 | n/a | n/a | 455.1 | 67.1 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 8 rounds on one test Mac, load 2.05-8.90) |
| 2026-12-08 00:31 | 4d095ef0 | device | 244.2 | 200.2 | 0 | 324.5 | 312.1 | 254.7 | 532.9 | 4.3 | 61 | 310.5 | n/a | n/a | 538 | 67.9 | 0 | iOS 27.3 (24C5058a) | pass |
| 2026-12-08 04:53 | ba3dfd42 | sim-ab | 493.1 | 243.2 | n/a | 300.1 | 303.5 | 348.6 | 452.8 | 4.2 | 50 | 305.3 | n/a | n/a | 456.1 | 66.1 | n/a | iOS 27.2 (24B91016s) | A/B base for ee91361b (scripts/perf-ab.sh, 5 rounds on one test Mac, load 1.60-8.13) |
| 2026-12-08 04:53 | ee91361b | sim-ab | 495.7 | 242.8 | n/a | 300 | 302.2 | 348 | 452.6 | 3.8 | 49 | 305.4 | n/a | n/a | 454.9 | 67.3 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 5 rounds on one test Mac, load 1.60-8.13) |

## Device launch A/B, 2026-12-08

Duo, iOS 27.3, tag `perf-baseline` against dev `32837105`, launch metrics only (the phone locked
before the rest of the device pass). No regression; every difference is within noise.

| Metric | perf-baseline | dev 32837105 |
|---|---|---|
| First frame (ms) | 238.1 | 228.6 |
| Search field ready (ms) | 192.1 | 191.4 |
| Last tab restored (ms) | 235.3 | 231.1 |
| Memory after launch (MB) | 67.2 | 67.9 |
| 2026-12-08 14:49 | ba3dfd42 | sim-ab | 506.9 | 245.6 | n/a | 300 | 303 | 353.7 | 452.8 | 4.2 | 50 | 305.5 | n/a | n/a | 454.5 | 66.3 | n/a | iOS 27.2 (24B91016s) | A/B base for 6c3043bc (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.42-8.95) |
| 2026-12-08 14:49 | 6c3043bc | sim-ab | 501.4 | 244.6 | n/a | 300.2 | 296.3 | 351.1 | 453 | 4.2 | 50 | 305.6 | n/a | n/a | 454.8 | 67.3 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.42-8.95) |
| 2026-12-08 17:38 | 89b8dc70 | sim-ab | 753.5 | 344.7 | n/a | 299.7 | 293.3 | 538.9 | 468.4 | 5.6 | 55 | 301.2 | n/a | n/a | 484.2 | 53.9 | n/a | iOS 27.2 (24B91016s) | A/B base for c1689af2 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 3.13-7.29) |
| 2026-12-08 17:38 | c1689af2 | sim-ab | 748.4 | 345.2 | n/a | 299.8 | 291.8 | 538.6 | 468.3 | 6 | 55 | 301.2 | n/a | n/a | 487 | 54.5 | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 3.13-7.29; inconclusive: memoryMB; the driver was stopped by an outside time limit after the rounds, rows written from its results) |
| 2026-12-08 18:10 | 89b8dc70 | sim-ab | — | — | n/a | — | — | — | — | — | — | — | n/a | n/a | — | 53.6 | n/a | iOS 27.2 (24B91016s) | A/B base for c674efda (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.71-6.82) |
| 2026-12-08 18:10 | c674efda | sim-ab | — | — | n/a | — | — | — | — | — | — | — | n/a | n/a | — | 53.9 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.71-6.82) |
| 2026-12-08 23:19 | ba3dfd42 | sim-ab | 497.7 | 245.1 | n/a | 300.1 | 301.8 | 352.2 | 453.1 | 3.9 | 50 | 291.9 | n/a | n/a | 459.1 | 66.2 | n/a | iOS 27.2 (24B91016s) | A/B base for f1b709b3 (scripts/perf-ab.sh, 6 rounds on one test Mac, load 2.68-7.77) |
| 2026-12-08 23:19 | f1b709b3 | sim-ab | 495.8 | 246.1 | n/a | 300.2 | 304.4 | 350.7 | 450.9 | 3.9 | 49 | 304.9 | n/a | n/a | 455.6 | 67.1 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 6 rounds on one test Mac, load 2.68-7.77) |
| 2026-12-08 23:47 | 2516b000 | device | 239.8 | 202 | 0 | 323.9 | 311.3 | 241.3 | 549.8 | 3.7 | 63 | 311.5 | n/a | n/a | — | 68.1 | 0 | iOS 27.3 (24C5058a) | FAIL |
| 2026-12-09 00:40 | ba3dfd42 | sim-ab | 500.2 | 243.9 | n/a | 299.9 | 303 | 348.7 | 452.4 | 4 | 50 | 302.8 | n/a | n/a | 456.3 | 66.1 | n/a | iOS 27.2 (24B91016s) | A/B base for 2516b000 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.25-8.29) |
| 2026-12-09 00:40 | 2516b000 | sim-ab | 503.9 | 243.4 | n/a | 300 | 297.7 | 351.6 | 453.3 | 4.2 | 50 | 305.2 | n/a | n/a | 454.8 | 66.9 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 8 rounds on one test Mac, load 2.25-8.29) |
| 2026-12-09 05:35 | ba3dfd42 | sim-ab | 743.6 | 341.4 | n/a | 299.7 | 298.7 | 531.5 | 468.2 | 5.8 | 56 | 300.5 | n/a | n/a | 478.1 | 53.1 | n/a | iOS 27.2 (24B91016s) | A/B base for 465fc653 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.91-7.22) |
| 2026-12-09 05:35 | 465fc653 | sim-ab | 743.2 | 342.3 | n/a | 299.8 | 295.1 | 530.5 | 468.5 | 5.9 | 56 | 299.4 | n/a | n/a | 486.4 | 54 | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 2.91-7.22; inconclusive: memoryMB) |
| 2026-12-09 07:49 | ba3dfd42 | sim-ab | 748.6 | 340.5 | n/a | 299.8 | 298.8 | 530 | 468.3 | 5.9 | 55 | 301.3 | n/a | n/a | 484.1 | 53.2 | n/a | iOS 27.2 (24B91016s) | A/B base for 865f0c5f (scripts/perf-ab.sh, 7 rounds on one test Mac, load 3.75-6.87) |
| 2026-12-09 07:49 | 865f0c5f | sim-ab | 718.4 | 341.4 | n/a | 299.7 | 299.4 | 529.2 | 468.4 | 5.7 | 56 | 302.4 | n/a | n/a | 483.8 | 54.3 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 3.75-6.87; better: launchMs) |
| 2026-12-09 09:43 | ba3dfd42 | sim-ab | 736.7 | 343.6 | n/a | 299.8 | 298.9 | 524.4 | 468.4 | 6.2 | 55 | 300.8 | n/a | n/a | 480.8 | 53.1 | n/a | iOS 27.2 (24B91016s) | A/B base for 26e582d0 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 3.40-7.35) |
| 2026-12-09 09:43 | 26e582d0 | sim-ab | 734 | 342.6 | n/a | 299.9 | 289.4 | 526.6 | 468.4 | 5.9 | 56 | 300.1 | n/a | n/a | 484.1 | 54 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 8 rounds on one test Mac, load 3.40-7.35) |
| 2026-12-09 11:33 | ba3dfd42 | sim-ab | 751.1 | 347 | n/a | 299.7 | 298.1 | 528.1 | 468.4 | 5.9 | 56 | 300.3 | n/a | n/a | 485.9 | 53.2 | n/a | iOS 27.2 (24B91016s) | A/B base for 26fdd7d1 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 3.42-6.45) |
| 2026-12-09 11:33 | 26fdd7d1 | sim-ab | 752.3 | 344.5 | n/a | 299.8 | 299.9 | 538 | 468.6 | 5.8 | 56 | 301.1 | n/a | n/a | 482 | 54.3 | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 3.42-6.45; inconclusive: linkPaintMs) |
| 2026-12-10 18:43 | e68259da7 | device | 322 | 254.7 | 0 | 317.1 | 291 | 232.3 | 533.3 | 6 | 62 | 305.8 | n/a | n/a | 549.3 | 92 | 0 | 0 | 0 | n/a | n/a | n/a | iOS 27.2.1 (24B156) | FAIL |
| 2026-12-10 19:29 | ba3dfd42 | sim-ab | 507.5 | 247 | n/a | 300 | 301.4 | 351.3 | 452.9 | 4.4 | 51 | 303.9 | n/a | n/a | 455.1 | 66.5 | n/a | iOS 27.2 (24B91016s) | A/B base for a7ec4310 (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.74-8.64) |
| 2026-12-10 19:29 | a7ec4310 | sim-ab | 504 | 248.2 | n/a | 300.2 | 292.5 | 352 | 452.2 | 4.1 | 50 | 305.9 | n/a | n/a | 455.8 | 67.8 | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.74-8.64) |
| 2026-12-13 15:40 | f4aecbf4 | sim-ab | 561.7 | 281.6 | n/a | 299.8 | 301.1 | 391.8 | 452 | 4.8 | 49 | 290.4 | n/a | n/a | 475.6 | 68.7 | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 109f7a04 (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.11-7.97) |
| 2026-12-13 15:40 | 109f7a04 | sim-ab | 569.3 | 282 | n/a | 299.8 | 292.6 | 393.6 | 452 | 4.6 | 49 | 289.3 | n/a | n/a | 474.7 | 68.3 | n/a | n/a | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.11-7.97) |
| 2026-12-13 21:47 | feefa784 | sim-ab | 669.9 | 331.8 | n/a | 299.8 | 302.8 | 491 | 469.2 | 5.5 | 54 | 304.1 | n/a | n/a | 502.7 | 55.2 | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 631b9028 (scripts/perf-ab.sh, 7 rounds on one test Mac, load 2.61-6.82) |
| 2026-12-13 21:47 | 631b9028 | sim-ab | 672 | 335.2 | n/a | 299.9 | 304.4 | 485.6 | 469.1 | 5.3 | 54 | 303.8 | n/a | n/a | 502.8 | 54.5 | n/a | n/a | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 7 rounds on one test Mac, load 2.61-6.82). Side pane slide (pane-spring): close frame work p95 0.76-0.83 ms, max 1.54-2.36 ms; one 18.8 ms iPad close frame in an earlier run did not come back in 9+ runs (likely the test setup), the slide meter logs it if it does, and the device pass checks it at 120 Hz. A 228 pt step at a reopen mid-close on a loaded test Mac was one legal capped tick (1/30 s at about 4860 pt/s), not a jump: the turn test now judges each driver tick, with the after-stall allowance for a capped tick and no tick past the cap |
| 2026-12-13 22:38 | ba3dfd42 | sim-ab | 675.8 | 315.1 | n/a | 299.7 | 303.1 | 478.4 | 468.8 | 4.4 | 54 | 304.4 | n/a | n/a | 477.2 | 53.2 | n/a | iOS 27.2 (24B91016s) | A/B base for 5521b9e1 (scripts/perf-ab.sh, 6 rounds on one test Mac, load 1.95-6.28) |
| 2026-12-13 22:38 | 5521b9e1 | sim-ab | 666.4 | 329.2 | n/a | 299.7 | 304.4 | 483.3 | 468.9 | 4.7 | 55 | 304 | n/a | n/a | 502.9 | 55.1 | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 6 rounds on one test Mac, load 1.95-6.28; worse: newTabMs +24.0 ms, +5.0%). Not this lane: against its dev base 80414057 the same metric is the same (481.8 vs 474.4 ms, -0.7%, 4 rounds, load 3.02-7.67), so it is dev's drift from perf-baseline |
| 2026-12-14 01:36 | ba3dfd42 | sim-ab | 672.7 | 318.9 | n/a | 299.8 | 294 | 479.4 | 468.8 | 5.1 | 53 | 305 | n/a | n/a | 473.1 | 53.3 | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 60edd41d (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.19-7.32) |
| 2026-12-14 01:36 | 60edd41d | sim-ab | 663.3 | 332.1 | n/a | 299.8 | 304.5 | 484.3 | 469.2 | 5.4 | 55 | 304.3 | n/a | n/a | 502.1 | 55 | n/a | n/a | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 8 rounds on one test Mac, load 2.19-7.32; worse: newTabMs; inconclusive: searchFieldMs). Dev drift since perf-baseline, lane same as dev: on the same test Mac, origin/dev feefa784 measured New Tab 502.7 ms and search field focus 331.8 ms (this head 502.1 and 332.1; search field focus +13.8 ms was inconclusive here); the lane A/B against origin/dev passed with all 11 metrics the same |
| 2026-12-14 05:38 | ba3dfd42 | sim-ab | 443.8 | 264 | n/a | 300.1 | 303 | 373 | 451.5 | 1.5 | 67 | 305.6 | n/a | n/a | 459.9 | 62.8 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 35f55281 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.51-8.69) |
| 2026-12-14 05:38 | 35f55281 | sim-ab | 450.8 | 275 | n/a | 300.1 | 335.4 | 373.8 | 452 | 1.5 | 68.5 | 293.6 | n/a | n/a | 486.2 | 69.5 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 8 rounds on one test Mac, load 2.51-8.69; worse: swipeMs, newTabMs, memoryMB; inconclusive: launchMs, searchFieldMs) |
| 2026-12-14 07:16 | ba3dfd42 | sim-ab | 444 | 264.9 | n/a | 300 | 302.3 | 365.7 | 451.6 | 1.4 | 67 | 305.5 | n/a | n/a | 462.3 | 60 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 904587e4 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.02-8.71) |
| 2026-12-14 07:16 | 904587e4 | sim-ab | 450.9 | 275.4 | n/a | 300 | 338.2 | 374.1 | 451.8 | 1.5 | 69 | 293.2 | n/a | n/a | 486.4 | 67.7 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 8 rounds on one test Mac, load 2.02-8.71; worse: swipeMs, newTabMs, memoryMB; inconclusive: launchMs, searchFieldMs) |
| 2026-12-14 08:12 | 8fb2d1fe | sim-ab | 448 | 272.5 | n/a | — | 335.6 | — | — | — | — | — | n/a | n/a | 477 | 60.6 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 35f55281 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 2.29-8.20) |
| 2026-12-14 08:12 | 35f55281 | sim-ab | 448.3 | 271.2 | n/a | — | 337 | — | — | — | — | — | n/a | n/a | 480.3 | 57.6 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 2.29-8.20; inconclusive: launchMs, memoryMB) |
| 2026-12-14 08:52 | 8fb2d1fe | sim-ab | — | — | n/a | — | 335.9 | — | — | — | — | — | n/a | n/a | 484.2 | 61.9 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 52759742 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 1.97-8.99) |
| 2026-12-14 08:52 | 52759742 | sim-ab | — | — | n/a | — | 336.5 | — | — | — | — | — | n/a | n/a | 486.5 | 61.2 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 1.97-8.99; inconclusive: memoryMB) |

## Gallery pin tap A/B, 2026-12-14

Lane `chat-gallery`, a Chat Info gallery with 2,400 items. Base `08629d70a` (the pin move starts when the
model read returns) against head `b6be5cf30` (the tap moves the tile at once; the read-again reconciles).
5 rounds, alternating base then head, both on test Mac 2, each run started below 1-minute load 15. Each
run makes 5 taps, so each side has 25 taps. Both sides ran the same measuring file,
`ChatGalleryTapMotionMeasureTests`.

Stop rule, the same on both sides: the first display-link frame after the tap where the tapped tile visibly
changes. A change is a difference in the presentation layer's opacity or position, or in a sublayer's
opacity or hidden flag, against a snapshot taken at the tap.

| Tap to first visible change (ms) | base 08629d70a | head b6be5cf30 |
|---|---|---|
| Median of 25 taps | 54.2 | 16.0 |
| Per-round medians | 54.1, 54.2, 51.4, 51.5, 68.9 | 15.7, 17.1, 17.4, 15.0, 17.0 |
| Slowest tap | 109.1 | 23.1 |

Pass: the head is below the base and below the 100 ms cap. The head's `messagesGalleryPinTapToMotion`
interval (tap to the first frame of the move) measured 21, 33 and 49 ms in the green run.

## Gallery cost bounds, 2026-12-14 (logged for the end-of-work perf pass)

Lane `chat-gallery`, `ChatGalleryCostTests` (2,400-item gallery, 1,200 tracked Hide Media items), main-thread
thread CPU against one frame (8.3 ms). Two runs on this Mac through the queue, each started below 1-minute
load 6, after three fixes: the conversation list skips its rebuild while off screen and updates only changed
rows when its order holds; month header contents are cached; the media viewer warms up in idle slices.

| Bound | Run 1 | Run 2 | Before the fixes (test Mac 2, load < 6) |
|---|---|---|---|
| Hide Media worst hold | 13.1 ms (miss) | 9.2 ms (miss) | 10.3-13.4 ms |
| Hide Media worst landing | 6.4 ms | 3.3 ms | 7.3-9.2 ms |
| Large gallery worst hold, seed 7 / 8 | 8.40 ms (miss) / 6.9 ms | 7.2 / 6.9 ms | 1.7-9.5 ms (viewer first open) |
| Large gallery worst landing, seed 7 / 8 | 6.5 / 7.7 ms | 3.4 / 3.7 ms | 5.3-11.7 ms |
| Viewer open, our own code | 3.9-4.0 ms | 2.0-4.3 ms | first open 8.3-9.5 ms |

Open misses, for the perf pass:
- Hide Media hold: the held Save during an unsend. Before the fixes, about 10 ms of it ran in other
  observers of the model: the conversation list's refresh (6.3-6.8 ms) and the chat screen's
  `modelChanged` (2.1-2.4 ms, its `measure` of the history). After the list fix the hold still reaches
  9.2-13.1 ms, so the list is likely on screen in that test, or the unsend reorders it, and it takes the
  full refresh path. Next step: measure which path the list takes there, then make the chat screen's
  unsend update incremental.
- Large gallery seed 7 hold 8.40 ms in one run: not profiled after the fixes.
- Seed 8 landings are under the bound in both runs. If they spike again, the next step is applying only
  the touched sections (`gallery-big-month`), with a frame-strip check of the pin tap.

## Hidden visit index, 2026-12-15 (lane `hidden-visit-index`; misses logged for the end-of-work perf pass)

A model change in a chat with something hidden, or under Hide Media, no longer passes over the whole
loaded history on the main thread for its covers (`HiddenIndex`, `HiddenPatch`). Debug builds, iPhone 17
simulator, package cost tests, dev 4a06400dc against the lane head, both on test Mac 2 within 15 minutes
(the dev run on test Mac 1 is in brackets). Medians in ms of main-thread time.

| Metric | dev | lane head | Goal |
|---|---|---|---|
| Arrival with hidden content, `modelChanged` at 60 / 3,000 (`ConversationCostTests.aMessageComingInWithHiddenContent`, change) | 0.56 / 35.48 [0.76 / 20.57] | 0.37-0.73 / 13.17-13.77 | flat |
| Same, main-thread total at 60 / 3,000 | 3.05 / 37.79 [3.68 / 22.38] | 2.29-4.95 / 15.66-17.86 | within 2x (or +2 ms) of 60 |
| Own send under Hide Media, thread CPU at 60 / 3,000 (`ConversationStateCostTests.aSendShowsUnderHideMedia`) | 28.43 / 107.96, ratio 3.80 [15.32 / 77.26, ratio 5.04] | 15.96-16.21 / 46.43-47.72, ratio 2.91-2.94 | ratio 2.0 |
| The index alone per arrival at 60 / 3,000 (`HiddenIndexTests.aMessageComingInCostsTheSameAt60And3000`) | (whole passes) | 0.08 / 6.53-7.94 | flat |

The gates are now regression guards at what the head reached, with room for a loaded Mac: the arrival
within 6x (or +20 ms) of 60 scaled by the same-run reference (dev's whole passes fail it on test Mac 2;
the test Mac 1 run of dev, 22.38 against 3.68 ms, would pass it: a coarse guard), the send under Hide
Media within 3.5x (dev fails it on both), and the index never more than the whole passes it replaces.

Open misses, for the perf pass:
- Arrival is not flat: with no word from the model on which rows changed, the index compares every loaded
  row on what hiding reads (mark, kind, media, quote), in place, about 2 µs a row in Debug. Next step: the
  model hands the rows its conversion did not reuse (`MessagesServiceModel.convert(_:reusing:)` already
  knows them) with a revision, so the index judges only those.
- Send under Hide Media at 2.9x: the same compare runs for each model change a send makes, and the rest of
  the send's main-thread work under Hide Media is not named yet (docs/feedback.md).
| 2026-12-15 14:58 | d0e54400 | sim-ab | — | — | n/a | 300 | 304.3 | — | — | — | — | 304.5 | — | — | — | — | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for fda6b658 (scripts/perf-ab.sh, 6 rounds on one test Mac, load 1.11-8.64) |
| 2026-12-15 14:58 | fda6b658 | sim-ab | — | — | n/a | 300 | 304 | — | — | — | — | 303.8 | — | — | — | — | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | pass (A/B against the row above, 6 rounds on one test Mac, load 1.11-8.64) |

## Passport card, 2026-12-15 (lane `passport-flip-mesh`; docs/decisions.md, "Passport: the card turns as paper")

The card drawn by the splash's renderer from cached pictures, against today's live card. Measured
by the lane's probe (`-PlainFlipProbe`, Debug: main-thread busy time and retired instructions per
display frame, missed frames, body evaluations of the card's faces, frames the card's renderer
drew), `PlainUITests/PassportFlipTests`, Debug builds on the iPhone 17 simulator, test Macs 1 and 2.
Debug numbers on a simulator compare old with new only; they are not a phone's. The opening is
measured on a settled app (`-PlainPassportOpenAfter 4`), from the present. Motion is a replay
(`-PlainTiltReplay`): a hand's sway at 30 Hz with sensor noise, then lying still with noise.

| Metric | today's card (4a5e01759, 9e54709b1) | drawn card (ccaff5efe, test Mac 1) | Goal |
|---|---|---|---|
| Tilting: main thread, ms/s | 45 | 3.2 | next to nothing |
| Tilting: body evaluations in 2.5 s | 72 | 0 | 0 |
| Lying still: main thread, ms/s | 27 | 3.9 | next to nothing |
| Lying still: body evaluations / frames drawn in 3 s | 86 / (live, 30 Hz) | 0 / 0 | 0 / 0 |
| Opening: longest main-thread frame, ms (no card in its place), same host | 448-1012 (446-483) | 451-1130 (418-1042) | not worse than today |
| Tap turn: longest main-thread frame, ms | 8-19 | 3-12 | under 16 |
| First turn of a launch (Duo inner, real fold), ms | (one 1 s stall before the warm-up) | 5.9, 7.1, 11.0 (load 59-113), no hold | under 16 |
| First turn of a launch (iPhone 17, test Mac 1 at load 58-125), main-thread frame | | 12-48 ms wall, 38-76 M instructions | at most ~75 M instructions |
| Drag turn: longest main-thread frame, ms | 8-82 | 5-10 | under 16 |
| Touch to the first moved frame, ms | 32 | 45-48 (the display link draws it: the main thread no longer waits for a drawable) | today's |
| Body evaluations while a turn moves | 0-6 | 0 | 0 |
| A drag's change on the main thread, instructions | (a body evaluation) | 2,400 | |
| Memory (footprint), MB | 53-66 | 60-62 (pictures 9.4 MB at 3x) | bounded |

Duo closed (outer) screen, drawn card: tap 12-15 ms longest, first frame 32 ms, lying still 0 frames,
tilting 3.9 ms/s with 0 bodies. The Duo's inner screen: see the lane's report (Device Hub).

Large main-thread stretches seen in a UI test's turn are often XCTest's own element queries, which
run on the app's main thread (`XCTElementQuery`, `XCElementSnapshot`): a Time Profiler trace of the
first turn of a launch on the Duo's inner screen (2026-12-16) shows them as every heavy stretch, and
the app's own turn at 11 ms. The probe's tests wait 1.2 s before asking anything for that reason.

What it took on the way, found by the probe: a dead band that judged stillness from the last frame
(noise kept a still phone drawing, 115 frames in 3 s: now from an anchor); a display link attached
again in a paused state (turns that waited for a fresh code stalled); and, older than this lane, the
Passport's whole list evaluated again for every new code (one 100 ms frame at the first view of the
back and at each renewal: the card now reads the code itself); and Metal finishing a pipeline's
compile on its first use, which landed in the first turn's main-thread frame (a second on the Duo's
inner screen): the kit now draws one off-screen frame with every pipeline as it is built.
The main thread never waits for the renderer in a turn (2026-12-16). Timed on iPhone 17, the old
first frame drawn on the main thread waited 0 ms for the display link to go, 0 ms for the drawing
lock and 1.2 ms for the GPU's schedule, but 32.9 ms for `nextDrawable` and the encode. A turn's
first frame is now the display link's, and `setCode` re-encodes a frame instead of waiting for it.
The cost: touch to first frame 45-48 ms instead of 32.

## Shared file lock cost, 2026-12-15 (lane `fix-suspend-lock`)

Uncontended lock and unlock through `SharedFileLock` (the 0xdead10cc fix, docs/decisions.md, "No file
lock across a suspension"). Cold = the shared background assertion had ended, so the lock started a
new one; warm = within its 300 ms linger. Phone numbers come from the DEBUG bench
(`-PlainSuspendLockProbe bench`, `Plain/SuspendLockProbe.swift`), simulator numbers from a package test
not kept in the repo (`build/fix-suspend-lock-proof/LockLatencyBench.swift`).

| Where | Case | n | Median | p95 | Worst |
|---|---|---|---|---|---|
| iPhone 14 Pro, foreground | cold | 300 | 381 µs | 490 µs | 1.9 ms |
| iPhone 14 Pro, foreground | warm | 300 | 28 µs | 39 µs | 105 µs |
| iPhone 14 Pro, right after going to the background | cold | 20 | 2.0 ms | 7.9 ms | 7.9 ms |
| iPhone 14 Pro, right after going to the background | warm | 20 | 31 µs | 149 µs | 149 µs |
| iPhone 17 simulator, dev (no fix) | effect lock | 300 | 245 µs | 11.5 ms | |
| iPhone 17 simulator, dev (no fix) | journal read | 300 | 144 µs | 60.8 ms | |
| iPhone 17 simulator, with the fix | effect lock | 300 | 274 µs | 19.5 ms | |
| iPhone 17 simulator, with the fix | journal read | 300 | 287 µs | 21.2 ms | |

Property walk (`seededPropertyWalks`, iPhone 17 simulator): 35.3 s on dev, 35.4 s and 35.8 s with the fix.
Simulator p95s swing by several times between runs; the phone is the measure.

## A send under Hide Media, the Plain Team mark, 2026-12-16 (lane `send-cost-team-mark`)

`ConversationStateCostTests.aSendShowsUnderHideMedia`: the send's extra main-thread work at 3,000
loaded messages over 60, in million instructions (one run per commit; the guard is 660).

| Build | Test Mac 1 | Test Mac 2 |
|---|---|---|
| 302ad5fe6 (12-15 11:43) | 603.9 | |
| d0e544000 (12-15 13:40) | 613.2 | |
| 46422caef (12-15 18:21) | | 603.5 |
| d6cc54ff6 (12-15 18:50) | 607.5 | |
| 620d89560, team-friend-design (12-15 18:58) | | 654.3 |
| dev 566982aea / f4157907a (12-16) | 662-664 | 655.3 |
| this lane (dev with the mark boxed) | 614.1 | 605.7 |

team-friend-design added `team: ChatTeamMark?` to every `ChatMessage` as a stored value: a large
struct, nil everywhere outside the help chat, copied and compared with every message. Held behind
one reference (`ChatTeamMarkBox`), the send is back where it was before the merge.

Open, for the end-of-work perf pass: the send's extra at 3,000 is still about 5.3 times the cost of
building the history's rows once (`walk` in the test, about 114-116 million instructions): its work
follows the length of the chat. Named by a profile (2026-12-16, lane `send-walks`: Time Profiler on
the iPhone 17 simulator's test process, `aSendShowsUnderHideMedia`, extra 621 million in that run;
59 main-thread samples on the send's path, teardown left out):

| Where | Share of the send's main-thread samples | Why it walks the history |
|---|---|---|
| `HiddenIndex.changedRows` (from `HiddenIndex.update`, `hiddenModelChanged`, `modelChanged`) | 61% | On every model change the send makes, it compares every loaded row on what hiding reads (mark, kind, media, quote), because the model does not say which rows changed. A send makes several: the optimistic row, sent, delivered (docs/feedback.md, 2026-12-15). It compares in place through pointers, but reads optional values out of each row (the quote's id, hidden flag and text, the file, the card): those copies are about 15% of the samples. A field added to `ChatMessage`, or to what this compares, is paid here once per row per change. |
| The rest of `HiddenIndex.update` (`step`, `judgeHiding`, `judgeAll`) | about 24% | Matching the new rows to the old (`step`) and judging the changed ones; `judgeAll` (about 5%) judges every row when the index starts over instead of stepping. |
| The rest of `modelChanged` (the title, `summary`) | about 12% | Per change, not per row. |

The cut, in order: (1) DONE 2026-12-16 (lane `send-changed-rows`, below): the model hands the
rows its conversion did not reuse, with a revision, so `changedRows` reads only those; (2)
until then, each row keeps a small hiding key (mark, kind, media, file, card, quote's id, flag and
text hash) built once when the row converts, so `changedRows` compares one value per row instead
of reading optional values out of every message; (3) find why the index starts over (`judgeAll`)
during a send, and step instead. Goal: the send's extra flat, within 2x of 60.

## Gallery viewer first open on the phone, 2026-12-16 (lane `gallery-hold-cost`; baseline for the end-of-work perf pass)

iPhone 14 Pro, iOS 27.2, Release, Plain Dev on the gallery fixture (`-PlainMessagesDesign gallery`:
Trail Crew, 3,000 items). A tap on the first photo tile in Info's gallery, 2 s after the gallery
showed, 10 fresh launches (`GalleryViewerOpenPerfTests.testFirstViewerOpenFromALargeGallery`,
`TEST_RUNNER_PLAIN_GALLERY_PERF=1`). The window measured is the tap plus 1 s.

| Metric | Median (10 runs) | Spread |
|---|---|---|
| Hitches (count, total, ratio) | 0, 0 s, 0.000 ms/s | 0 in all 10 |
| Viewer zoom, `messages.viewer.open` | 0.433 s | RSD 0.2% |
| App CPU time over the window, every thread | 2.87 s | RSD 0.8% |
| App instructions retired over the window | 17.1 billion | RSD 0.6% |

No dropped frame on the first open.

Parked for the end-of-work perf pass (lane `gallery-hold-cost`, 2026-12-16): two worst holds of
`ChatGalleryCostTests` read over one frame on some hosts and run under a 25 ms ceiling, printed
every run, until the pass brings both back to 8.3 ms:
- The large gallery's structural round 5 (seeds 7 and 8): the test clock crosses midnight into
  February 2027, a new photo arrives (`replaceHistory`) and a Save is held over that read. The
  model change and the new month's landing can run on the main thread inside the Save's hold,
  depending on how they order with its read: about 15.5-16 ms of main-thread work (instructions at
  4.5 a nanosecond) on one Mac, about 1 ms on the test Macs, the same code (3e4c3507b and dev alike,
  Xcode 27.2 and 27.3 alike). The held viewer tap before it is 0.6 ms.
- Hide Media's worst hold (`aHeldTapAndAReadAgainStayUnderAFrameWithHideMedia`): about 19.6 ms on
  the same Mac, 4.6-5.2 ms on the test Macs; a held Save over a model change too, its round not
  yet named.
The pass: name the work inside those holds to the line (a timed event list in the hold's window,
`holdDetailsForTest`), keep it out of a held action's wait, and restore the 8.3 ms limit.

## Gallery landings: a second mode at 8.2-8.6 ms, 2026-12-16 (parked for the end-of-work perf pass)

`ChatGalleryCostTests`' worst landing (main-thread work, instructions at 4.5 a nanosecond, limit 8.3
ms) reads about 6.1-6.9 ms in most runs and 8.2-8.6 ms in some: on dev 566982aea, test Mac 2, seed 8
3 of 10 and Hide Media 3 of 10, this Mac Hide Media 5 of 10; on 3e4c3507b (12-15, before Plain
Team), test Mac 2, seed 8 1 of 10 and Hide Media 2 of 10. So not new. On dev of 2026-12-16 after the
day's merges: this Mac 0 of 18, test Mac 2 2 of 18 (under load 100-140).

Measured to the phase: the high runs are a pin-move landing whose `cover` phase reads 2.54-2.57 ms
against 0.08-0.5 ms; every other phase is the same in both modes. On that path the phase is the pin
tap's own CPU plus the refresh (`ChatInfoViewController`, the pin-move landing:
`pinMovePhasesForTest = [cover: tap.cpu + refreshCPU]`, with `tap` from `pinActionElapsedForTest`).
The other landing path (the revert, `pinMovePhasesForTest = [cover: refreshCPU]`) does not clear
`pinActionElapsedForTest`. Likely cause, not yet proven (the probe that reads which tap each
landing adds was cut by the time box): a pin tap whose landing took that path leaves its CPU behind,
and a later pin's landing counts it as its own, about 2 ms. Fix idea: consume (clear)
`pinActionElapsedForTest` on every landing path, and record which tap turn it belongs to so a
landing adds only its own tap. The limit stays 8.3 ms.

## Reactors read under load, 2026-12-16 (lane `plain-team-new-message`; logged for the end-of-work perf pass)

`ReactorsCostTests.readingWhoReactedAt60And3000` (median read under 16 ms) missed twice inside
the whole MessagesTests target on a busy test Mac: 20.0 ms (`local`) and 22.6 ms (mac1). Run
alone, back to back on `local`, it passed 3 of 3 at dev's tip d7c91916c (tree fa03132c) and 3 of
3 at the lane's 4ba5749f4 (tree 51d1c088), each whole test 0.17 to 0.21 s: not this lane's
change. The miss comes with the full target's load; the perf pass looks at whether the bound
should hold under a full run or the test should run alone.

## A send under Hide Media, flat, 2026-12-16 (lane `send-changed-rows`, cut 1 of the send's walks)

The model names, for each new window of a chat's history, the messages its conversion made anew
instead of reusing (`convertNoting`), with a revision (`messageChanges(in:since:)`, one window on
only: across more the reuse by place does not add up, Codex on 60d2b9d46). The hidden index
compares only those rows, each checked to stand where it stood; anything not known compares every
row as before. `ConversationStateCostTests.aSendShowsUnderHideMedia`, million instructions of
main-thread work per send:

| Build | Test Mac 1: 60 / 3,000 (extra) | Test Mac 2: 60 / 3,000 (extra) |
|---|---|---|
| dev before (with the Plain Team mark boxed) | 98.4 / 712.4 (614.1) | 98.3 / 704.0 (605.7) |
| this lane | 93.2 / 99.0 (5.7) | 93.1 / 96.8 (3.7) |

The send no longer follows the length of the chat; the guard is now the plain send's (at most
twice the work at 60), which one walk of the history fails. Left of the open item: cuts 2 and 3
(a per-row hiding key, why the index starts over during a send) now matter only for the changes
the model cannot name (marks ahead, Plain Team's chat).

## Gallery: one Hide Media pin move's apply turn at 9.15 ms, 2026-12-16 (open, for the end-of-work perf pass)

`ChatGalleryCostTests.aHeldTapAndAReadAgainStayUnderAFrameWithHideMedia`, with each turn held to a
frame (lane `landing-tap-turn`): in 1 of 3 runs on test Mac 2 (lane head eb80a3459), one pin
move's apply turn read 9.95 ms of main-thread work (instructions at 4.5 a nanosecond), limit 8.3 ms.
Its phases: apply 9.15 ms against 4.4-4.8 ms in every other pin move of these runs, layout 0.61,
redraw 0.05, cover 0.09. One turn really over a frame, not a sum: the measure before would have
failed it too. The other runs, and test Mac 1's (2 runs), stay at 5.7-6.0 ms for the busiest turn.
Not named yet: which pin move (its section and what the snapshot apply did; a whole-list apply, a
new month section, or a fallback from section steps are the first things to read from
`listAppliesForTest` and the landing's steps), and what makes it come in some runs only.
| 2026-12-18 02:17 | ba3dfd42 | sim-ab | 435.1 | 254.1 | n/a | 300 | 303.6 | 353.7 | 452.7 | 1.4 | 66 | 303.4 | — | — | 459.9 | 60.1 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for 403d5bbb (scripts/perf-ab.sh, 8 rounds on one test Mac, load 1.60-8.06) |
| 2026-12-18 02:17 | 403d5bbb | sim-ab | 435.6 | 258 | n/a | 300.1 | 317.5 | 356 | 452.7 | 1.4 | 68 | 292 | — | — | 485.7 | 65.9 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 8 rounds on one test Mac, load 1.60-8.06; worse: swipeMs, newTabMs, memoryMB; inconclusive: launchMs) |

## End-of-work perf pass, 2026-12-18 (lane `perf-pass-1217`)

The A/B above: dev 403d5bbb3 against `perf-baseline` (ba3dfd42), test Mac 1, 8 rounds, load
1.6-8.1, 11 simulator metrics (the two close metrics have no test at `perf-baseline`). Worse: bar
swipe +20.9 ms (+6.9%), New Tab +23.4 ms (+5.1%), memory +4.5 MB (+7.4%). Inconclusive: launch
(+0.3%, interval -34 to +37 ms). The other 7 are the same. These are the three that had drifted by
2026-12-14 (lane `dev-perf-drift`, paused then).

Bisect, dev's first-parent app-code merges (numbered as in that lane), `perf-ab.sh perf-baseline
<sha> --tests testBarSwipe,testNewTabToSearchField,testMemoryWithTenTabs`, test Mac 1:

| Step | Commit | Swipe | New Tab | Memory |
|---|---|---|---|---|
| #113 | 0f51e1a84 | +36.1 ms (+12.5%), worse | +23.6 ms (+5.1%), worse | +4.6 MB (+7.9%), worse |
| #94 | b90fb80d4 | no data (the build's own test fails in setup, `menu.newTab`) | -5.6 ms (-1.2%), same | +1.1 MB (+1.8%), inconclusive |
| #104 | 6f6635143 | no data (same) | -0.7 ms, same | +1.0 MB, inconclusive |
| #107 | bff177518 | no data (same) | +1.8 ms (+0.4%), same | +1.7 MB (+2.9%), inconclusive |
| #108 | 86fc3842b | +29.9 ms (+9.8%), worse | +26.2 ms (+5.7%), worse | +3.3 MB (+5.6%), worse |
| #110 | 7a8b7b1eb | +25.0 ms (+8.3%), worse | +27.4 ms (+6.0%), worse | +6.0 MB (+11.3%), worse |

So New Tab and most of the memory went worse at #108, msg-button-taps. Swipe can't be timed before
#108 (each build runs its own test), and is worse from #108 on.

Cause, named with diagnostic signposts (diag commits only, never merged; perf-baseline and dev
0f59b9eff with the same regions, test Mac 1). Everything in the swipe's hand-off and in New Tab
cost the same on both, except taking the old page off screen in `show(_:)`:

| Step, ms | perf-baseline swipe | dev swipe | perf-baseline New Tab | dev New Tab |
|---|---|---|---|---|
| Old web view detached | 10-13 | 41-44 | 5-6 | 15-16 |
| The claim's `page.becomeFirstResponder()` (next turn) | never runs | 23 | never runs | 12-14 |
| Hand-off / New Tab to keyboard start | 17-22 | 50-51 | 65-66 | 82-88 |

With a hardware keyboard the page holds the keys (decisions, "Safari's gestures and keys"). The
simulator counts the Mac's keyboard as attached. #108 let the claim give the keys to the page when
the browser held them (Codex r63). At perf-baseline the browser kept them after launch and the page
never took them, so baseline paid neither cost. Now each tab switch took the old web view out of
the window while it held the keys: it gave them up on the spot, a WebKit and keyboard round trip
inside the hand-off. The claim then made the new page take them from nothing. Phones without a
keyboard never paid this.

Fix (branch `perf-pass-1217`): the keys pass straight from page to page inside the switch. The pool
only hides a detached web view that holds the keys (`detach(_:keepingKeys:)`). The switch gives the
keys to the new page (the claim's own conditions), or to the field New Tab opens next, and then the
hidden view leaves the window. No turn passes between, so a key typed right after a switch can only
land on the page on screen. A first try ran the claim on the next turn and settled it in
`BrowserWindow.sendEvent` before a key. Codex blocked it: `UIPress.responder` is fixed when
UIApplication dispatches the event, so a key in that gap could still reach the hidden old page.

That in-switch hand-off (4802a9899) measured worse: passing the keys page to page costs the same
~45 ms whichever way it is done (perf-baseline vs 4802a9899, test Mac 1, 3 rounds: swipe +39.9 ms,
worse, hand-off 66 ms; New Tab +10.7 ms, same; memory +5.4 MB, worse). So the hand-off now waits
for the next turn, out of the swipe (`passKeysOn` / `handOffKeys`): the page that left keeps the
keys, hidden, until then, and `PlainApplication.sendEvent` runs a waiting hand-off before UIKit
dispatches any key. New Tab's field still takes the keys at once. Two UI tests type a key right
after a bar swipe, one with the hand-off held 8 s: the key ran the hand-off, and at dispatch it
went to the page on screen, never the page that left (isolated Debug notes; the simulator gives
a page's scripts no typed key, on dev too, so neither a scroll nor a keydown count can show it).

Step (1), app code perf-baseline vs e75e16e9e (diag tests only on both sides), test Mac 1, 5 rounds:

| Metric | perf-baseline | Step (1) | Difference | 95% interval | Verdict |
|---|---|---|---|---|---|
| Bar swipe (ms) | 295.2 | 304.1 | +4.4 (+1.5%) | [-5.1, +13.8] | same |
| New Tab to keyboard at rest (ms) | 462.5 | 471.2 | +9.7 (+2.1%) | [+1.0, +18.4] | same |
| App memory with 10 tabs (MB) | 58.5 | 62.4 | +4.2 (+7.2%) | [+0.1, +8.3] | worse |

The swipe's hand-off is 19 ms again (perf-baseline 20, dev 50). New Tab's keyboard start is 75 ms
against 65: the field taking the keys from the page, which UIKit does at once. Memory is not the
keys: dev with the page never taking them (diag b1b0246ad) was also +4.8 MB (54.2 to 62.3). It
stays open, hunted next inside #108.

Reactors read: not a regression. `ReactorsCostTests` run alone on test Mac 2, 5 times: 0.06-0.07 ms
at both 60 and 3,000 messages (limit 16 ms). The 20-22 ms misses of 2026-12-16 were load only.

Gallery parked holds: on test Mac 2 (3 runs) round 5's held Save reads 1.0-1.4 ms and Hide Media's
worst hold 4.8-5.3 ms, both under 8.3 ms. The 15.5-19.6 ms readings came from one other Mac; the
25 ms ceilings stay until they are measured there.

Gallery page landing over a frame (fixed, branch `perf-pass-1217`): `ChatGalleryCostTests`' large
gallery failed on dev in 3 of 11 runs (seed 8, worst landing 8.42-8.53 ms, limit 8.3). Named by a
debug count of cells per landing (`build/perf-pass-1217-proof/diag-landing-cells.patch`): the slow
landing is a page landing that finds no cell to reuse and makes 5-7 new tiles, each about 0.5 ms
(the first in a run 3.2 ms), plus their first layout. Every `ChatMediaTile` built its play plate,
glyph and two caption labels in init, though a photo shows none of them. They are now made the first
time a tile shows them. Test Mac 2, instruction-counted main-thread work:

| Landings whose cells were all new | dev (29 landings) | fix (31) |
|---|---|---|
| Cell configure and display, mean | 1.65 ms | 0.94 ms |
| Layout, mean | 0.59 ms | 0.32 ms |
| Runs with a page landing over 6 ms | 3 of 11 (diag runs) | 0 of 16 |

Same host, alternating jobs, 6 runs a side (load 2-150): worst landing median 5.81 / 5.81 ms on dev
(seed 7 / 8), 5.73 / 5.76 ms with the fix; max 6.15 ms on dev, 5.83 ms with the fix. The pin move
whose total reads 8.27 ms (cover 2.58 ms) is a sum over its turns; its busiest turn is about 6 ms.

App memory with 10 tabs, +4.2 MB on step (1), where it goes (open, for the owner). It is not the
keys (above), and it does not grow with use: two tabs after 0, 1 and 20 switches read +1.1, +1.8
and +1.8 MB against perf-baseline. A probe at the end of the 10-tab flow (diag only) counted 22 more
views and layers, every one new UI since perf-baseline (`BrowserRootView`, the pill grabber, the
host label, the toast button, the search rows' scroll view, one bar-button stack, 2 image views, 10
plain views), malloc in use +1.6 MB, internal memory +3.5 MB, graphics 0.

A heap census of the app at rest after the same flow, one run a side, test Mac 2 (`heap` and
`vmmap --summary` on the simulator's Plain process; perf-baseline 0c5b386e8 and step (1) 6691266aa,
both with the diag probe; output in `build/perf-pass-1217-proof/census.out`, `census-base.out`,
`classdiff.txt`):

| Malloc zone, allocated | perf-baseline | Step (1) |
|---|---|---|
| Default zone (the app's own objects) | 30.2 MB | 28.7 MB |
| QuartzCore | 503 KB | 475 KB |
| WebKit Malloc (in the app process) | 16.8 MB, 72 MB freed but held | 114 MB, none held |

| Region, dirty | perf-baseline | Step (1) | Difference |
|---|---|---|---|
| WebKit Malloc (with its empty pages) | 88.4 MB | 103.9 MB | +15.5 MB |
| Malloc Small + Large | 34.5 MB | 33.1 MB | -1.4 MB |
| CG Raster Data | 0.3 MB | 1.5 MB | +1.2 MB |
| `__DATA` + `__DATA_CONST` (bigger app binary) | 16.7 MB | 18.2 MB | +1.5 MB |

The 148 biggest classes by count add +0.7 MB net, spread thin: `NSMutableDictionary` storage +134
KB, `CFString` +68 KB, method caches +58 KB, arrays +81 KB, Auto Layout observations +32 KB (670
more), trait collections +28 KB, keyboard layout tree `UIKBTree` +22 KB (277 more), `CGImage` +11 KB (33 more).
No class or cache of Plain's own is in the list; nothing holds over 150 KB more. The app's own heap
is not bigger, and the WebKit zone's reading is a snapshot of its allocator's own timing (perf-
baseline held 72 MB of freed pages that step (1) had already given back), not a fix target. So the
+4.2 MB is spread over the features added since perf-baseline (their views, images, code and
caches), with no single fix that keeps them. The metric stays worse than baseline; the owner
decides.

## bar-reveal-scroll-up (dev 97fd5e57a, 2026-12-18)

A move up mid-page brings the tab strip back with the bar on the top-bar screens. `perf-ab.sh` against
dev 703daec7, test Mac 2, 8 rounds, load 1.8-7.1: exit 4. No metric is worse; 10 are the same
(bar swipe +2.0%, interval -1.8 to +14.7). Three launch metrics are inconclusive with intervals
across zero (first frame +0.0%, search field focus +1.6%, last-tab launch +4.1%); the change
touches no launch code. They go to the end-of-work perf pass. iPad `testCollapsePerf`, 3
interleaved rounds of 5: `toolbar.scrollStep` median 103 µs on dev, 97 µs on the branch; scroll
drag and deceleration 2.167 s on both.

## perf-pass-1217 step 1: tab-switch key hand-off (dev 049106c30, 2026-12-18)

A tab switch hides a web view that held the keys and hands them to the new page on the next turn,
out of the swipe. A waiting hand-off runs before UIKit dispatches any key; New Tab's field takes
the keys at once. `perf-ab.sh` against the tag `perf-baseline`, test Mac 1, 5 rounds: swipe
295.2 ms vs 304.1 ms (+4.4 ms, interval -5.1 to +13.8, same); New Tab 462.5 vs 471.2 ms (+9.7 ms,
interval +1.0 to +18.4, same). The swipe's key hand-off is 19 ms (20 at baseline, 50 on dev before).
Memory after the 10-tab test stays worse (+4.2 MB) and is not this change: a build without the claim
showed it too. Probes point at about 22 more views with layers plus heap; the hunt continues in
perf-pass-1217.

Owner decision, 2026-12-19: the +3 to +4.2 MB on the 10-tab memory metric against perf-baseline is accepted as the cost of the UI added since then. The end-of-work A/B treats memory up to +4.2 MB over perf-baseline as at baseline; every other metric is still held at or below it.

## perf-memory-1220: the 10-tab memory against perf-baseline (2026-12-20)

The end-of-work A/B of 2026-12-20 (`perf-ab.sh perf-baseline origin/dev`, dev 319eb88e, test Mac 1,
3-8 rounds) failed on memory only: 59.7 vs 68.1 MB, +7.8 MB, interval +2.3 to +13.4, about 3.6 MB
past the +4.2 MB the owner accepted on 2026-12-19. Dev has not grown since that accepted level; the
extra reading is the metric's noise.

The metric has two levels. A run right after the simulator is reset often reads 63-71 MB. Later
runs read 53-61 MB. The same perf-baseline build read 53.3-53.4 MB in one A/B and 59.7-61.0 MB in
the next, on the same Mac. Medians per run, test Mac 1, memory test only:

| A/B | Base runs (MB) | Candidate runs (MB) | Difference | 95% interval |
|---|---|---|---|---|
| perf-baseline vs 58d936799 (before any-emoji) | 65.7, 53.4, 53.3, 53.4 | 71.7, 63.0, 56.5, 56.1 | +5.4 | +0.3 to +10.4 |
| perf-baseline vs 1d64299f4 (packages-polish) | 66.7, 59.8, 59.7, 61.0 | 71.6, 70.0, 65.4, 63.7 | +5.9 | +0.9 to +10.9 |
| 049106c30 (step 1, the accepted level) vs dev 0614400cd | 70.5, 59.4, 55.8, 55.6, 56.0, 56.4, 56.0, 55.7 | 63.1, 63.1, 55.8, 56.4, 60.9, 56.4, 56.3, 56.4 | +0.4 | -2.7 to +3.4 |

So the bisect over dev's merges since 049106c30 could not name a step. Each step's difference
to perf-baseline was within the spread of the base alone. The direct A/B of the accepted level
against dev, 8 rounds, reads +0.4 MB.

A probe after the same flow (`DiagMemoryProbe`, diag branches only, never merged; step 1 vs dev,
3 rounds, test Mac 1) found no new object since the accepted level:

| After the 10-tab flow | Step 1 | Dev |
|---|---|---|
| Views / layers in the window | 441 / 480 | 441 / 480 (every class the same count) |
| Malloc in use | 32.8-33.1 MB | 32.9 MB |
| Graphics footprint | 0 | 0 |
| Physical footprint per round | 70.4, 62.6, 63.6 MB | 70.8, 66.8, 64.8 MB |

What moves is the memory outside malloc. Internal memory is 96-101 MB on both, which is more than the
footprint: the allocators' freed pages, given back to the system on their own timing (the WebKit
Malloc zone in the app process, `End-of-work perf pass, 2026-12-18`). When the sample lands before
or after that release decides the level. No feature or object since 049106c30 holds memory,
so there is nothing to make lazy or share. The metric stands at the 12-19 accepted level (+4.2 MB
over perf-baseline). No code change.

Launch, settled with more rounds: `perf-ab.sh perf-baseline 0614400cd --tests testLaunch --rounds 8
--max-rounds 16`, test Mac 1, load 2.2-7.4: first frame 437.1 vs 442.0 ms, +4.6 ms (+1.1%), interval
-27.7 to +37.0, margin ±21.9, 16 rounds, still inconclusive. The interval does not narrow with
rounds (8 rounds this morning: -28.7 to +37.7), so it is the launch test's own spread, not a shift.
The point difference is +1%, under the 5% margin.

## End-of-work comparison, 2026-12-20 (dev b0b8a7e77 and 63ce772d9)

`perf-ab.sh perf-baseline b0b8a7e77`, test Mac 1, iPhone Duo simulator, 3 to 8 rounds. dev 63ce772d9
adds only help text and Plain Team's welcome line to b0b8a7e77.

| Metric | Baseline | dev | Difference | 95% interval | Verdict |
|---|---|---|---|---|---|
| Launch to first frame (ms) | 437.2 | 434.6 | +5.4 (+1.2%) | -19.1 to +30.0 | inconclusive |
| Launch to search field focused (ms) | 252.5 | 259.2 | +6.8 (+2.7%) | +1.4 to +12.2 | same |
| Gallery open (ms) | 300.0 | 300.2 | +0.3 | -4.8 to +5.4 | same |
| Bar swipe (ms) | 294.7 | 304.1 | +1.6 | -8.5 to +11.7 | same |
| Launch to last tab (ms) | 354.2 | 356.2 | +4.4 (+1.3%) | -7.4 to +16.3 | same |
| Address pill to keyboard (ms) | 452.8 | 452.2 | -0.4 | -5.4 to +4.6 | same |
| Keystroke to suggestions (ms) | 1.5 | 1.4 | -0.0 | -0.1 to +0.0 | same |
| Link tap to first paint (ms) | 67.0 | 67.0 | +0.7 | -5.1 to +6.4 | same |
| Gallery card to page (ms) | 303.4 | 287.7 | -15.9 (-5.2%) | -25.9 to -5.9 | better |
| New Tab to keyboard (ms) | 460.6 | 471.4 | +9.1 (+2.0%) | -3.7 to +21.9 | same |
| Memory, 10 tabs (MB) | 61.6 | 67.1 | +6.3 (+10.2%) | +0.7 to +11.8 | worse |

- **Memory** was past the accepted +4.2 MB in 4 rounds, so it was measured against the accepted level
  itself: `perf-ab.sh 049106c30 63ce772d9 --metrics memoryMB --rounds 8 --max-rounds 12`: 61.3 vs
  61.2 MB, mean -0.2 MB, interval -3.9 to +3.4, 12 rounds. The tool calls it inconclusive, because
  single rounds still swing by up to 10 MB either way, but the mean shows no growth since that level.
- **Device gate** (iPhone 14 Pro, iOS 27.2.1, 96a25589f): every hitch ratio is 0, tab close and gallery
  card close included, and every budget holds except launch to first frame, 318 ms against the 300 ms
  limit. That is not new. The launch tests alone, `perf-baseline` and then dev on the same phone, five
  launches each, medians: first frame 321 and 324 ms, search field focused 252 and 255 ms.
- **Launch** is the same open point as this morning: the test's own spread, +1%, under the margin.
- **Tab close and gallery card close** have no data: both tests fail on the baseline build itself in
  every round. The device gate measures them.
| 2026-12-21 00:10 | 96a25589f | device | 318 | 260.9 | 0 | 291.5 | 295.9 | 230.2 | 533.7 | 8 | 60 | 308.1 | 543.5 | 465.1 | 548.2 | 99.2 | 0 | 0 | 0 | 0 | 0 | 0 | iOS 27.2.1 (24B156) | FAIL |
| 2026-12-21 20:52 | 7ae2adeb | sim-ab | — | — | n/a | — | — | 354.6 | — | — | 67 | — | 505.7 | — | — | 62.9 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for fc6c2b71 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 1.62-8.27) |
| 2026-12-21 20:52 | fc6c2b71 | sim-ab | — | — | n/a | — | — | 361 | — | — | 68 | — | 505.3 | — | — | 65.7 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | inconclusive (A/B against the row above, 8 rounds on one test Mac, load 1.62-8.27; inconclusive: memoryMB) |

## Motion audit: springs in even steps (2026-12-21)

The swipe back to the opener and the Back tap on the test iPhone (iPhone 14 Pro, iOS 27.2.1, Release
Plain Dev, no Low Power Mode, not warm), read each frame from the page's drawn position by a display
link. One build held all versions; "plain" and "even" are 5 slides of each kind, Core Animation 1.
Steps: points moved in each frame from the first after the release (the tap: from its start), medians.
Unevenness: how far a step is from the mean of its neighbours.

| Move | Spring | First steps (pt a frame) | Unevenness | At rest |
|---|---|---|---|---|
| Flick | plain (`Animation.spring`, from rest) | 8, 0, 4.8, 16, 15.2, 24.9 | 41% | 589 ms |
| Flick | even (`Motion.even`, the finger's pace) | 8, 0, 15.7, 20, 22.5, 23.7 | 8% | 573 ms |
| Flick | Core Animation, the finger's pace | 12.9, 16.7, 20.4, 22.9, 23.8, 23.9 | 9% | 495 ms |
| Slow swipe | plain | 2, 0, 3.7, 12.4, 11.2, 19.3 | 41% | 573 ms |
| Slow swipe | even | 2, 0, 7, 11.4, 14.3, 15.9 | 7% | 572 ms |
| Slow swipe | Core Animation | 5.2, 9.7, 13.6, 15.6, 17.1, 17.1 | 8% | 502 ms |
| Back tap | plain | 0, 0, 5.8, 19.3, 17.5, 30.1 | 40% | 429 ms |
| Back tap | even | 0, 5.7, 14.6, 20.5, 24.1, 26 | 7% | 411 ms |
| Back tap | Core Animation | 13, 19.8, 23, 25.8, 26.7, 26.6 | 7% | 394 ms |

"Even" ships. One still frame (8 ms) after a release remains, as before. The Core Animation version
starts a frame or two sooner, but in 2 of 3 Release runs XCUITest then waited 60 s for the app to go
idle at every later step, and the plain and even ones never did.
| 2026-12-22 00:52 | ba3dfd42 | sim-ab | 653.8 | 355.1 | n/a | 299.7 | 297.5 | — | 468 | — | — | — | — | — | 486.8 | 53.3 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | A/B base for ca1909e8 (scripts/perf-ab.sh, 8 rounds on one test Mac, load 3.05-7.25) |
| 2026-12-22 00:52 | ca1909e8 | sim-ab | 643.5 | 362 | n/a | 299.6 | 295.4 | — | 484.5 | — | — | — | — | — | 506.2 | 56.8 | n/a | n/a | n/a | n/a | n/a | n/a | iOS 27.2 (24B91016s) | FAIL (A/B against the row above, 8 rounds on one test Mac, load 3.05-7.25; worse: newTabMs, memoryMB; inconclusive: launchMs, searchFieldMs) |

## The address bar's opening: standstill, jumps and the keyboard (2026-12-23, lane `field-focus-motion`)

Read from screen recordings on the open iPhone Duo simulator, one test Mac, in the order new, dev, dev,
new: 24 openings per version and screen (upright dev 23, one could not be read). Median (worst):

| | Flat, dev | Flat, new | Upright, dev | Upright, new |
|---|---|---|---|---|
| Longest standstill during the rise, ms | 68 (117) | 0 (17) | 62 (192) | 0 (10) |
| Biggest jump in one frame, % of the way | 33 (52) | 17 (45) | 35 (53) | 18 (26) |
| Keyboard first seen after the field starts, ms* | 110 (163) | 95 (217) | 100 (248) | 47 (68) |

*Openings paired by the Mac's idle CPU, within 15 points: 22 pairs flat, 19 upright.

The rule set beforehand, per screen, was a worst keyboard at most 34 ms above dev's worst. One flat
opening misses it (217 against 163 ms; the keyboard slides in, it does not pop). The lead accepted it
on these numbers: dev's own worst over both screens is 248 ms, and the 34 ms was set on too few
openings. Not measured yet: the test iPhone, 20 openings per version. A late keyboard there is a hotfix.
Main thread held for 300 ms after the tap (iPhone 17 simulator, 6 openings each): the keyboard is
announced 60 ms after the field starts on dev (46 to 75), 65 ms with the change (46 to 82).

## The sticker ages and falls (2026-12-23, lane `notice-leaving`)

Test iPhone (14 Pro, 120 Hz, optimized build), three stickers with fixed seeds. GPU per frame, ms.
"Falls" is counted from its glue failing until it is off the screen.

| | Middle | 95th | Worst |
|---|---|---|---|
| Pressed on (as on dev) | 1.6 to 1.8 | 1.9 to 2.0 | 2.5 to 3.4 |
| Ages | 1.0 | 1.0 | 1.0 |
| Falls, full scale, one sample a pixel | 3.6 | 3.7 to 3.8 | 3.8 |
| Falls, full scale, four samples (chosen, full height all the way) | 4.3 | 4.4 to 4.5 | 4.5 to 4.6 |
| Falls, two pixels a point from just before the last corner lets go | 1.0 | 1.9 to 2.0 | 3.1 to 3.6 |

- Chosen by the lead: full scale throughout. With fewer pixels a point the words went soft in one
  frame, seen in enlarged frames. The target was 1.8 ms; 3.6 ms fits a frame of 8.3 ms and is needed
  for about 0.6 s.
- Four samples in the fall, as in the film the owner approved: with one, the line where the sheet
  folds over itself had steps. It ages at one. The frame that changes from one to four came 8.3 ms
  after the last in all three.
- 0 hitches (XCTest's metric) in 5 scrolls while it leaves, and in 5 each with and without a
  sticker. That metric does not see the late frames below.
- CPU per frame 0.1 to 0.2 ms. Its whole leaving is solved once, off the main thread, in 70 ms.
- The cost follows the pixels of the drawn area, not the sheet's: about 1 ms for each million.

**Open for the final speed pass: late frames as the drawn area grows to full height.** Dev has them too.

| | Growth in the fall | Growth 0.2 s before the glue fails (chosen) |
|---|---|---|
| The sticker's frames, the app's own timing (`presentedTime`) | one hold of 33 ms, then 12.5 and 16.7 ms | the same kind, 25 to 33 ms, while the sheet hardly moves; none late in the fall, 3 of 3 |
| The last 0.2 s of drying, GPU per frame, the app's own timing | 1.0 ms | about 3.6 ms |
| The whole screen, with a dot that moves every frame, Instruments | dev: 3 of 4 growths, 3 or 4 frames of 12.5 to 16.7 ms, 50 to 90 ms after | the same, in the one growth it kept |

- Full height from the start (Instruments): no growth, but the same late frames at 2 of 3 starts of
  drying and 1 of 2 arrivals. At rest it holds 39 MB of Metal memory, against 23 MB (the app's own
  count). What a large resting layer costs over a page that scrolls is not measured.
- Not known: the cause. A jump in the GPU's work from about 1 to 4 ms a frame would fit.
- Metal memory a second after it left: 1.8 MB, its renderer freed.

## The sticker falls off the bottom (2026-12-23, lane `notice-fall`)

GPU time of one frame of the fall, drawn by the app's shader on test Mac 1 (M6), two rounds, middle
of five passes. The drawn area now reaches the window's bottom edge; before, it ended 190 pt under
the sticker.

| Screen | Before: middle / worst | Now: middle / worst |
|---|---|---|
| iPhone 17 (402 × 874 at 3×) | 0.24 / 0.60 ms | 0.51 / 0.78 ms |
| Open Duo (600 × 669 at 3×) | 0.28 / 0.59 ms | 0.54 / 0.85 ms |
| iPad (600 × 1376 at 2×) | 0.14 / 0.35 ms | 0.45 / 0.76 ms |

About twice the time, on a Mac's GPU. A frame at 120 a second has 8.3 ms. Not measured on a phone yet.

## Private folds, profiles turn (2026-12-23, lane `mode-motion`)

From the tap to the end of its first commit, in ms on the main thread, fold or turn against the
crossfade it replaces, taken in turn in one run. Middle / worst of 10 each, simulators.

| | iPhone 17 light | iPhone 17 dark | Open Duo |
|---|---|---|---|
| Into private: fold | 19.6 / 37.1 | 13.3 / 21.0 | 28.5 / 48.3 |
| Into private: crossfade | 37.1 / 58.2 | 27.0 / 38.8 | 41.9 / 49.7 |
| Out: fold | 19.4 / 27.4 | 13.0 / 27.0 | 32.7 / 41.0 |
| Out: crossfade | 36.9 / 48.1 | 27.2 / 40.2 | 43.2 / 53.0 |
| Another profile: turn | 6.7 / 16.2 | 18.1 / 33.8 | 14.5 / 17.2 |
| Another profile: crossfade | 11.4 / 18.4 | 16.6 / 19.1 | 14.4 / 31.0 |

- The 33.8 is the first tap of its series, and 27 of it is the new list being laid out, which both
  motions do. The turn's own part (its picture and its layers) was 1.4 at most.
- One tap into private after 12 s of rest took 53.0 on the dark run, 24 of it the page's picture. The
  crossfade's slowest on that run was 494.7, and a change between two regular tabs took up to 910.

## The opening pressed into paper: the keyboard after it (2026-12-24, lane `launch-relief`)

Cold starts of Release builds on the test iPhone (iPhone 14 Pro), launched and ended from the command
line, in the order A B C A B C, 8 in a block, each block's first left out: 14 each. Median (range), in ms
from the dive's start.

| | A: dev `63e8a215e` | B: with the press | C: the press's wait, no press |
|---|---|---|---|
| The field asks for the keyboard | 525 (468-556) | 469 (452-497) | 482 (456-503) |
| Keyboard will show | 606 (569-635) | 578 (561-607) | 593 (567-614) |
| Keyboard did show | 1000 (960-1028) | 971 (952-1005) | 985 (963-1012) |
| The main thread's longest stretch before that | 138 (104-182) | 91 (87-96) | 91 (88-95) |

- **Simulator only: the keyboard is about 12 frames late there.** On the iPhone 17 simulator, on a busy
  Mac, its first visible frame came at 282 ms after the splash on dev and 476 ms with the press. On the
  phone it is no later than on dev. Do not chase the simulator's number.
- On dev the start screen's picture was drawn just before or while the keyboard was asked for. It now
  waits for the splash to end, so the asking comes sooner; the picture is drawn while the keyboard
  rises, which iOS animates in another process.
- The dive itself comes 0.8 s later than before, by design (docs/decisions.md): the press, its burst
  and its settling. The times above count from the dive, so they leave that out.

The launch comparison, `scripts/perf-ab.sh`, iPhone 17 simulator on test Mac 1, dev `e9eaa22d0` against
`708f88083`, load 1.6-7.8:

| | dev | new | Difference | 95% interval | Verdict |
|---|---|---|---|---|---|
| First frame (ms) | 441.2 | 447.2 | -3.8 (-0.9%) | -34.4 to +26.9 | inconclusive |
| Search field ready (ms) | 260.3 | 260.8 | -0.3 (-0.1%) | -9.7 to +9.1 | same |
| New Tab to keyboard at rest (ms) | 470.1 | 472.5 | +1.8 (+0.4%) | -7.3 to +10.9 | same |
| Memory with 10 tabs (MB) | 56.3 | 62.2 | +4.7 (+8.3%) | -0.2 to +9.5 | inconclusive |

- **Memory was really up, by about 6 MB: closed below.** The tool calls it inconclusive for one round of
  dev at 71 MB; in the other seven the new build is 5 to 11 MB higher every time.
- **A new tab's sheet comes 0.5 s later by design** (`FixedChoices.newTabSheetDelay`: the start screen is
  seen being made first). `newTabReady` moves by that much and is no regression. The keyboard, which takes
  typing from the first moment, is where it was (the third row).

### The relief's pictures out of Plain's memory (2026-12-24, lane `relief-memory`)

The start screen's relief pictures, about 2.6 MB a mode at 3x, were all of it: with 4 tabs dev held
59-60 MB, 54 with no pictures, 56-57 with only the shown mode's. They now lie in nameless files read
through a mapping (docs/decisions.md). `scripts/perf-ab.sh`, simulator on test Mac 2, dev `1e0b4d552`
against `d32766bfb`, load 2.0-7.4:

| | dev | new | Difference | 95% interval | Rounds | Verdict |
|---|---|---|---|---|---|---|
| Memory with 10 tabs (MB) | 61.1 | 55.8 | -5.3 (-8.7%) | -5.5 to -5.2 | 8 | better |
| New Tab to keyboard at rest (ms) | 492.4 | 488.5 | -2.9 (-0.6%) | -5.9 to +0.1 | 8 | same |
| First frame (ms) | 719.3 | 726.3 | +6.6 (+0.9%) | -24.3 to +37.6 | 10 | inconclusive |

- The first frame's margin is 36 ms, so its interval reaches just past it. The pictures are made at idle,
  after that frame.
- **Handing the pictures to Core Animation on the main thread, test iPhone (iPhone 14 Pro).** With the
  pages in memory 0.1-0.5 ms, from ordinary memory 0.3-0.8 ms. After iOS had dropped most pages, with
  2.4 GB filled: 7.9 ms. That is one sample, of about half a mode's pictures; a whole mode may take longer.

## Return, and the start screen's card (2026-12-24, lane `perf-submit`)

Release builds on the test iPhone (iPhone 14 Pro), timed in the app: every turn of the main thread, named
spans, and a stack every millisecond. Dev `ce52ba0a7` against the lane. Medians (range), in ms.

| | dev | new |
|---|---|---|
| Return, the address differs from what was typed: its turn (6 each) | 78.2 (74.7-78.7) | 65.1 (61.2-69.6) |
| The same: the sheet's motion on its way after | 70.8 | 56.8 |
| Return on a whole address, the text the same: its turn (6 each) | 68.8 (62.8-80.1) | 67.5 (59.5-75.1) |
| The card's picture at launch, main thread | 83.1, while the keyboard rises | 7.9, once it is up |
| The card's picture for a new look, main thread | 86.7 (64.3-104.6), 5 draws | 7.5 (3.8-12.4), 5 draws |

`scripts/perf-ab.sh`, simulator on test Mac 1, dev's code (`6e075c1c6`) against `16c07f7e4`, load 1.7-7.8:

| | dev | new | Difference | 95% interval | Rounds | Verdict |
|---|---|---|---|---|---|---|
| Return to a free main thread (ms, not budgeted) | 39.5 | 32.9 | -6.5 (-16.5%) | -8.0 to -5.0 | 8 | better |
| First frame (ms) | 449.1 | 448.1 | -13.1 (-2.9%) | -39.0 to +12.9 | 12 | inconclusive |
| Search field ready (ms) | 261.4 | 261.9 | +1.7 (+0.7%) | -1.3 to +4.8 | 8 | same |
| Address bar tap to keyboard at rest (ms) | 466.9 | 466.7 | -0.1 (-0.0%) | -2.8 to +2.6 | 8 | same |
| New Tab to keyboard at rest (ms) | 469.8 | 470.0 | +0.6 (+0.1%) | -1.6 to +2.8 | 8 | same |
| Memory with 10 tabs (MB) | 60.7 | 62.3 | +1.3 (+2.2%) | -0.4 to +3.0 | 10 | same |

- The first frame's interval ends at +12.9, inside its margin of 22.5: not slower. It is wide the other way.
- **The 0.3 s after Return was not seen.** One turn held the thread for 63 to 80 ms, all of it 89 to 114 ms
  in the first half second. The simulator on a busy Mac came up to 196.
- **Where Return's turn went on dev:** the keyboard working over the field's new text 33 (only when it
  changes), the keyboard letting go 22, the sheet's close 15 (its two layouts 6, its motion 8), the
  buttons 3, the load 2. The text now waits for the keyboard; 13 of its 33 are gone, the rest is work the
  keyboard does as it leaves.
- **Where the card's 83 went:** 73 were pixels (the paper's pattern, the glow, the mark's shadows), 9 the
  copy's layout, 2 noting it down. The pixels are made off the main thread now.
- **Left:** the keyboard letting go (the system's), and the kept gallery's build, 48 ms a second after the
  first page, which already waits for a quiet moment.

## Launch: what the first frame doesn't need (2026-12-24, lane `perf-launch`)

The first frame had grown since `perf-baseline`. What Plain did before it and nobody saw now waits
(docs/decisions.md, same title).

Test iPhone (iPhone 14 Pro), Release, launches started by the system and timed in the app from `main()` to
the first frame. 3 rounds with the arms rotated, 8 launches each, ms (the rounds' medians in brackets):

| | perf-baseline | dev (`8e37cc11c`) | new (`ba759133a`) |
|---|---|---|---|
| First frame, no tab | 174.5 (171.3, 174.5, 176.9) | 198.2 (197.5, 198.2, 199.0) | 176.9 (176.9, 175.8, 180.7) |
| First frame with the last tab | 115.6 (115.1, 118.0, 115.6) | 142.9 (143.5, 142.0, 142.9) | 119.7 (119.7, 119.9, 119.7) |

The same phone under `xcodebuild`, medians of 5 per round. Baseline and new ran in one session, 1.0 and dev in
a later one:

| | perf-baseline | 1.0 | dev | new |
|---|---|---|---|---|
| First frame | 318, 320, 312 | 323, 326 | 366, 357 | 343, 344, 343 |
| First frame with the last tab | 235, 233, 222 | 231, 233 | 273, 265 | 241, 237, 242 |
| Search field ready | 242, 251, 246 | 251, 256 | 266, 272 | 256, 272, 262 |
| Address bar tap to keyboard at rest | 534, 534, 534 | 533, 534 | 550, 549 | 550, 546, 552 |
| New Tab to keyboard at rest | 530, 532, 532 | | | 542, 541, 539 |

`scripts/perf-ab.sh`, simulator on test Mac 1, `perf-baseline` against `ba759133a`:

| | perf-baseline | new | Difference | 95% interval | Rounds | Verdict |
|---|---|---|---|---|---|---|
| First frame (ms) | 442.9 | 453.4 | -0.2 (-0.0%) | -28.1 to +27.7 | 12 | inconclusive |
| First frame with the last tab (ms) | 357.9 | 363.6 | +8.0 (+2.2%) | -1.2 to +17.3 | 10 | same |

The same host, dev (`8e37cc11c`) against `ba759133a`, load 1.98-8.17:

| | dev | new | Difference | 95% interval | Rounds | Verdict |
|---|---|---|---|---|---|---|
| First frame (ms) | 456.2 | 447.9 | -0.5 (-0.1%) | -37.1 to +36.2 | 8 | inconclusive |
| Search field ready (ms) | 269.7 | 261.3 | -7.6 (-2.8%) | -12.9 to -2.4 | 7 | same |
| First frame with the last tab (ms) | 386.3 | 364.4 | -35.4 (-9.2%) | -54.4 to -16.4 | 5 | better |
| Address bar tap to keyboard at rest (ms) | 466.7 | 468.1 | +0.7 (+0.1%) | -3.0 to +4.3 | 5 | same |
| New Tab to keyboard at rest (ms) | 471.7 | 470.2 | -1.6 (-0.3%) | -10.1 to +7.0 | 5 | same |

- **Under `xcodebuild` the loader waits for the test runner** at every framework that loads, and other work waits
  for its lock. Samples put about all of the 27 ms the first frame seemed to be behind the baseline there;
  started by the system it is 2 behind.
- **The keyboard's 3 to 4% on the simulator** is mostly the page holding the keys: a simulator always reports the
  Mac's keyboard. Told there is none, New Tab was level (+1.9) and the search field +3.3.
- **Left:** 2 to 4 ms to the baseline on the phone, and its address bar tap to keyboard, 15 ms over the baseline
  on dev and here alike (measured under `xcodebuild` only).

## Address bar tap and New Tab to keyboard, on the phone (2026-12-24, lane `perf-keyboard`)

Test iPhone (iPhone 14 Pro), Release, without `xcodebuild`: the app called what the address bar's tap and the
New Tab button call, and timed the keyboard's own notices. 4 rounds with the arms rotated, 10 of each a round
after one that is not counted, ms (the rounds' medians in brackets):

| Keyboard at rest | perf-baseline | 1.0 | dev (`20ded050d`) |
|---|---|---|---|
| Address bar tap | 515.0 (520.5, 514.1, 509.8, 516.0) | 517.5 (517.0, 505.2, 518.3, 518.1) | 532.3 (530.4, 534.1, 524.8, 537.0) |
| New Tab | 501.7 (503.1, 497.1, 502.8, 500.7) | 499.4 (496.8, 496.8, 502.1, 503.2) | 504.0 (505.4, 505.0, 502.8, 503.0) |

- **The keyboard starts at the same time in all three**, 105 to 111 ms after either.
- **New Tab's 10 ms under `xcodebuild` are 2 without it.**
- **The tap's 17 ms are the notice, not the keyboard.** Once the search sheet has settled the page's address is
  selected, and the system's select-all holds the main thread for 20 to 25 ms, on the baseline too. The notice that
  the keyboard rests waits behind it. The sheet starts with the keyboard since 23 December, so it settles, and
  selects, about 14 ms later than it did. In the two sampled taps of ten that show no selection before it, the
  notice came at 500 and 507 ms, as New Tab's does, which selects nothing.
- **After the keyboard starts, dev does less on the main thread than the baseline:** 38 ms against 56.
- **Left as it is.** The time inside the selection is the system's. Selecting earlier would show the highlight on a
  moving field; selecting after the notice would only move the number.

## Private pours in as ink (2026-12-26, lane `private-fill`)

Test iPhone (iPhone 14 Pro), Release, without `xcodebuild`: the app made each change itself, 12 times in and
12 times out per place. Medians in ms from the tap; "first" is the first frame of the motion on the screen,
"commit" the end of the main thread's work, "late" the changes with one frame late. The fold is `36f363cc8`.

| | Ink: first in / out | Fold: first in / out | Ink: commit in / out | Fold: commit in / out | Ink: late in / out |
|---|---|---|---|---|---|
| Start screen | 66 / 110 | 110 / 106 | 71 / 73 | 68 / 64 | 0 / 0 |
| Page | 69 / 118 | 87 / 115 | 54 / 80 | 44 / 72 | 2 / 0 |
| With search | 95 / 127 | 134 / 145 | 116 / 112 | 101 / 108 | 0 / 0 |
| Page with a video | 57 / 129 | 84 / 121 | 56 / 87 | 44 / 78 | 0 / 0 |
| Switcher | 82 / 85 | 102 / 99 | 37 / 35 | 40 / 41 | 2 / 1 |

- Way out, "first" is the surface; the picture darkens before it.
- **Memory:** 20 to 26 MB more at its most during a change, the fold 15 to 21. After all of them the app stood at
  83.6 MB, with the fold at 79.2.
- **GPU:** at most 4 ms a frame.
- **After this run** a drain's surface was made to wait until its picture is whole ink (not in the table). Run again
  on the same phone, 12 times in and 12 out over a white page and in the switcher: no late frame in 48 changes. The
  surface of a drain now starts 144 ms after the tap over a page (118 before) and 174 ms in the switcher (85), and
  is out of the window at 554 and 582 ms; the picture darkens from the commit on, at 80 and 39 ms. Pours start as
  before, at 68 and 85 ms.
- **How long Leave Private holds the main thread** (simulators on test Mac 1, full speed, no recorder, load 5 to 38;
  six times from the private start screen on each; the first hold after the tap, ms, median and range), the ink with
  the dimming drain (`4ab3dbaa0`) against the last build before the ink (`22c753a0f`):

  | | Before the ink | Ink |
  |---|---|---|
  | iPhone 17 | 107 (102-116) | 116 (88-118) |
  | iPhone Duo, closed | 105 (103-111) | 124 (105-141) |

  A second hold of 41 to 62 follows on both, in both builds. The surface starts 153 ms after the tap on both devices
  (medians; 122 to 203); before the drain dimmed (`f72c67fb0`) 178 and 173. **For the final speed pass:** the closed Duo's 19 ms more. A film of the closed Duo on the
  same Mac at load 26 to 47 once showed some 2 s before the surface; not seen again, its cause not found.
- **At 60 Hz, by the motion's own arithmetic, not filmed:** 25 to 27 frames with the surface in the window, the
  largest step 7.3% of its height (62 points on an iPhone 17), and no step more than 4.2 points longer than the one before.

## The launch splash's fold and dive, on the phone (2026-12-26, lane `logo-fold`)

Test iPhone (iPhone 14 Pro), Release, under `xcodebuild`, dev `649763b54` against the lane, in blocks of old, new,
old, new, then old, new, new, old. Medians; the splash is on in every start.

| | dev | lane |
|---|---|---|
| `launch.firstFrame` (20 starts each) | 346 ms | 348 ms |
| `launch`, the search field ready (20 each) | 266 ms | 265 ms |
| Ordinary start: skipped refreshes, whole splash (20 each) | 26 | 28 |
| Ordinary start: the fold alone (10 each, mean) | 7.7 | 8.8 |
| First run: the fold alone (10 each, mean) | 4.4 | 4.9 |
| GPU frames done after they were due | 0 | 0 |
| Main thread, setting up Core Animation's fold (fresh install only, 6 each) | 1.9 ms | 6.1 ms |

- **How a skip is counted.** The renderer keeps each drawn frame's target time from its `CAMetalDisplayLink`; a gap
  of 16.7 or 25 ms between two of them is a refresh that got no new frame. An ordinary start draws about 97 frames.
  The rest between the landed fold and the dive (one gap of 92 to 100 ms) is by design and not counted. The fold's
  own numbers and the first run's came from copies of both builds that also reported at the landing.
- **Open, on dev as here: about a quarter of the splash's refreshes get no new frame.** It is not a display at 80:
  the gaps settle into 8.3, 8.3, 16.7 ms, which is 90 frames a second, often after 15 to 20 frames at a clean 120.
- **Best guess, not proved: the GPU's time.** A refresh is 8.3 ms. Folds whose slowest frame took the GPU 10 ms or
  more skipped 10 to 14 times (once 6); those under 8 ms skipped 0 to 8 times. No frame is late against its own due
  time, because the display link hands out later ones. To try first: the whole screen is drawn with 4x
  multisampling although only the mark moves. For the final speed pass.
- **Not measured:** the frames of Core Animation's fold, which the system draws, and the memory given back.

## Frameless's push with the paper made ahead, on the phone (2026-12-26, lane `frameless-paper`)

Test iPhone (iPhone 14 Pro, 120 Hz), Release, isolated runs, no `xcodebuild`. The app called what the finger's
push and the tap on the edge call: a quick push is 44 pt in 50 ms, a slow one 110 pt in 500 ms; ten of each, in
and back, regular and private, so 40 ways in and 40 back for each build. Medians, regular / private:

| | dev | paper made ahead |
|---|---|---|
| Paper there before the push | 0 of 40 | 40 of 40 |
| Paper drawn, in and back | 80 of 80 | 80 of 80 |
| Quick push to the bar's first moved frame, ms | 32.2 / 31.7 | 31.7 / 31.9 |
| Quick push let go to the paper's first frame, ms | 44.0 / 39.9 | 44.2 / 43.2 |
| Main thread in the turn it lets go, quick / slow, regular, ms | 3.5 / 8.9 | 3.9 / 8.8 |
| Late frames of the paper, in / back | 0 / 40 | 0 / 40 |

- **No difference where the shader was compiled before.** The paper is made in 20 to 50 ms, within a quick push.
  The first push after a new install, where it takes 379 ms, was not measured here. The first making after
  installing over an older copy took 47 to 52 ms: the compiled shader was still there.
- **The one late frame of every way back (25 ms) is on dev too.**
- **Making it at rest:** 0.04 ms of the main thread, no late frame, 5 to 6 MB kept the first time and up to about
  0.3 MB for a new look.
- A simulator A/B of launch, link tap and memory with ten tabs (3 rounds) had level medians and was inconclusive.
- Measured with the paper made at a low priority. It is made at the push's own priority since, off the main thread
  still; not measured again.

## The lost page: the error text and one frame of a run (2026-12-26, lane `lost-page`)

Package tests on an iPhone 17 simulator, test Mac 2, one run for each build, right after each other, on a Mac
other lanes use too. A throwaway probe, not kept. The error text is a new error page made, laid out and
committed, 100 times. A frame is one 1/120 s step of a run and its commit, 3,000 times.

| | dev's error page | with the game |
|---|---|---|
| Error text, main thread, median / p90, ms | 1.26 / 3.64 | 2.36 / 5.14 |
| One frame of a run, median / p99 / worst, ms | none | 0.033 / 0.15 / 1.39 |

- **The error text costs about 1.1 ms more of the main thread (open, for the end-of-work perf pass).** That is less
  than one frame at 120 Hz (8.3 ms). The play line and the game's view are made in the same turn as the text;
  the view could be made in the turn after it. Not tried.
- Of 3,000 frames, 3 took over 1 ms. None came near 8.3 ms.
- Not measured on a phone.

### From the press to the plane in the air (2026-12-26, lane `lost-page-2`)

A Release build on the test iPhone, 10 presses each, by signposts (a throwaway UI test, not kept). The press is
the button's action; the end is the step whose frame has the plane off the ground.

| | median, ms | worst, ms |
|---|---|---|
| Play Instead, pressed as soon as a new error page has its button (`page.lostPageTakeOff`) | 7.8 | 8.2 |
| Play Again | 7.9 | 8.2 |
| The resting world drawn, off the main thread (`page.lostPageMake`) | 30 | 30 |
| Then what only a run needs, off the main thread (`page.lostPageMakeRun`) | 54 | 56 |

- That is one frame at 120 Hz.
- Before, a run waited for the strips to be drawn: at most those 54 ms on this phone, but 2 s in an unoptimised
  build on a simulator, as a film showed. Now the plane leaves at once, and the run waits only if a strip that is not drawn
  yet comes near (over a second into a run).

## Speed pass, part one: memory with ten tabs, and 120 Hz in search (2026-12-27, lane `speed-pass`)

### Memory

iPhone Duo simulator, test Mac 1 alone, Release, `testMemoryWithTenTabs`, 5 rounds of each build in turn. Read
once a round, after the fourth closing of the switcher. MB.

| | perf-baseline | dev `932bf24ab` | with the four fixes |
|---|---|---|---|
| Live allocations, each round | 31.7, 31.3, 31.5, 31.3, 31.2 | 34.5, 34.4, 34.4, 34.3, 34.4 | 32.2 in all five |
| Footprint, each round | 67.2, 56.1, 51.9, 59.9, 56.4 | 69.8, 61.8, 60.3, 60.3, 54.9 | 59.5, 53.6, 56.8, 59.9, 54.0 |
| The test's own number, median | 63.0 | 64.9 | 61.5 |

- **Read the steady numbers beside the footprint.** One build's footprint moved by 15 MB between rounds (52 to 67 on
  the baseline) while its live allocations moved by 0.5. The steadiest reading is all dirty and swapped memory, the
  TOTAL row of the regions in `vmmap -summary <pid>`: medians 65.9 on the baseline (once 67.8), 71.5 on dev, 69.5 with
  the fixes, and the rounds of dev and of the fixes lie within 0.3. So dev had really grown by 5.6 MB, not only by the
  3.0 of live allocations, and the audit's +7.2 (interval +0.1 to +14.3) was mostly true. Why the footprint moves is
  not proved. Live allocations are the malloc zones' TOTAL there, the column of bytes allocated.
- **The four fixes give back 2.2 of the 3.0 MB:** the cookie banner rules' texts read from a mapped file, one
  AutoFill and one reader script for all tabs, paper tiles but the first in a mapped file, Plain Team's picture
  and the icon previews mapped.
- **What is left: 3.6 MB dirty.** Malloc's pages 1.6 (0.8 of it live, among it the field's options), `__DATA_CONST` 0.9 from
  the bigger binary, which may not count on a phone (not measured), CoreAnimation 0.3, memory of other owners 0.3,
  `__DATA` 0.2, a JPEG encoder 0.1. The kits of the private ink and the frameless paper stay: made later, their
  first use could wait.
- Not counted here: memory the GPU holds. The simulator does not show it.

### The display's rate, on the phone

Test iPhone (iPhone 14 Pro), Release, no `xcodebuild`, a throwaway probe: 11 openings of search and 4 starts a
round, 3 rounds. "Every spring" asked for 120 Hz only in all of the app's springs and the splash; what is kept asks for
it in the search sheet, its field's border and the splash. "Before" and "every spring" took turns; "kept" ran
later, alone.

| | before | every spring | kept |
|---|---|---|---|
| Openings with frames of 12.5 ms | 33 of 33 | 25 of 33 | 26 of 33 |
| Such frames in an opening, median | 7 | 1 | 1 |
| Tap to keyboard at rest, ms, median | 496 | 492 | 491 |
| Refreshes the splash skipped, median of 12 starts | 40.5 | 30 | 34.5 |

- **Nothing asks for the rate at rest.** In 33 openings and 33 closings, 1 s after each no animation in any window
  asked for 80 Hz or more, and the sheet's own link was off.
- **Low Power Mode and Reduce Motion** decide where they did: that code is unchanged. Reduce Motion has its test
  (`underReduceMotionNothingMoves`). Low Power Mode was not tried on the phone.
- **The splash still skips refreshes.** Once a frame takes the GPU more than about 6 ms, every second refresh gets
  none. The kept arm's starts overlap with those before (27 to 46 against 31 to 49), so its gain is likely, not proved.

### Tap to keyboard: where the 9 to 12 ms are

- The simulator's address tap and New Tab start the keyboard 9 and 12 ms later than perf-baseline. Sampled
  twice for each build, the added time is inside the field's `becomeFirstResponder`: the web page gives up the
  keys, then the system lays out the keyboard's keys again. The baseline does neither.
- The page holds the keys only while a hardware keyboard is attached, and a simulator always reports one (decisions,
  "Safari's gestures and keys"). That a phone without one pays nothing fits the phone's numbers of 24 December
  (above), and part two confirms it on this code.

## Speed pass, part two: launch, and the comparison with perf-baseline (2026-12-27, lane `speed-pass`)

### Tap to keyboard without a hardware keyboard

iPhone Duo simulator, test Mac 1 alone, 15 taps of each kind a build, median ms. The last column is the same build
told that no hardware keyboard is there (a throwaway argument):

| | perf-baseline | dev with part one | told there is none |
|---|---|---|---|
| Address tap, keyboard starts | 53.5 | 63.2 | 55.5 |
| New Tab, keyboard starts | 63.6 | 77.0 | 67.7 |
| Address tap, keyboard at rest | 452.9 | 470.0 | 468.6 |
| New Tab, keyboard at rest | 456.7 | 469.7 | 459.9 |

- **Most of the later start is the page handing the keys over**, which only an attached keyboard asks for. Left as it is.
- The address tap's 16 ms to rest stay without one: the notice waits behind the system's select-all (24 December, above).

### Launch

- **The address field's layout log took 3.8 ms of the main thread in a launch**, in samples from `main` on (24 starts a
  build): each time the field takes the focus it looks for the text's views by class name, and `String(describing:)`
  searches for protocols first. It reads the names with `NSStringFromClass` now; the log's text is the same.
- **Started by the system**, as a person starts it (`simctl launch`, a tab store on disk without tabs, 36 starts a
  build, four at a time in rotation, test Mac 1 alone), median ms:

| | perf-baseline | dev `932bf24ab` | that with the memory fixes | dev `0063efbd8` | with the log fix |
|---|---|---|---|---|---|
| `launch`: `main` to the search field's focus | 153.0 | 158.7 | 158.7 | 158.4 | 156.3 |
| `launch.firstFrame` | 216.8 | 207.5 | 205.1 | 193.2 | 208.3 |

- The first frame lands on one of two refreshes, near 192 or near 220 ms, so its median jumps with the share. No build
  is behind the baseline there.
- The 3 ms that stay to the focus have no name: in the samples, the rest of the way there is shorter than the baseline's.
- **Started by the UI test, launch is slower than the baseline, and why is not known.** The gate's `testLaunch` on three
  builds in turn, 35 starts each, ms:

| | perf-baseline | dev `932bf24ab` | dev `0063efbd8` |
|---|---|---|---|
| Fast starts, median (count) | 415 (22) | 452 (24) | 443 (17) |
| Slow starts, over 485, median (count) | 525 (13) | 554 (11) | 554 (18) |

- About 30 ms, in both groups and on both days' builds, and absent when the system starts the app. The two groups make
  the gate's verdict "inconclusive": read it beside starts by the system.

### The comparison with perf-baseline

`scripts/perf-ab.sh perf-baseline 0063efbd8` in parts on test Mac 1, iPhone Duo simulator, both builds in turn inside
each part. It holds the speed pass's part one, not the log fix. Medians:

| Metric | perf-baseline | dev | Difference (95% interval) | Margin | Rounds | Verdict |
|---|---|---|---|---|---|---|
| Launch to first frame, ms | 441.7 | 464.9 | +34.8 (-18.3 to +87.8) | 22.1 | 8 | inconclusive |
| Launch to search field, ms | 252.9 | 257.8 | +4.9 (-1.3 to +11.2) | 12.6 | 4 | same |
| Launch with a last tab, ms | 357.5 | 359.8 | +4.8 (-12.2 to +21.7) | 17.9 | 6 | inconclusive |
| Link tap to first paint, ms | 66.0 | 67.0 | +0.3 (-6.8 to +7.5) | 8.3 | 3 | same |
| Address tap to keyboard at rest, ms | 452.5 | 468.9 | +16.2 (+11.6 to +20.9) | 22.6 | 4 | same, a known cost |
| New Tab to keyboard at rest, ms | 456.4 | 469.6 | +13.3 (+5.1 to +21.4) | 22.8 | 3 | same, a known cost |
| Switcher opens, ms | 300.0 | 300.0 | 0.0 (-0.4 to +0.5) | 15.0 | 3 | same |
| Bar swipe settles, ms | 297.0 | 300.0 | +4.0 (-9.6 to +17.7) | 14.8 | 4 | inconclusive |
| Keystroke to suggestions, ms | 1.4 | 1.4 | -0.1 (-0.1 to 0.0) | 8.3 | 3 | same |
| Switcher card tap to page, ms | 303.3 | 288.8 | -8.9 (-17.5 to -0.3) | 15.2 | 6 | inconclusive: same or faster |
| Memory, ten tabs, MB | 59.8 | 63.8 | +3.9 (+1.7 to +6.1) | 3.0 | 3 | worse |
| Tab close; switcher card close | none | | | | 0 | not compared: the baseline fails both tests |

- **Address tap and New Tab are slower**, inside the margin: both intervals lie above zero. The causes are above.
- **Memory** was +7.2 MB before the pass. +3.9 is inside the +4.2 MB the owner accepted, but the interval, up to +6.1,
  does not prove it.
- **Inconclusive is not "same".** The card tap's interval lies below zero: it is not slower. Last tab and swipe were stopped at 6 and 4 rounds to keep the jobs short. They and
  launch run again with a fixed number of rounds on the release branch.

## Device gate of 1.1.0 (2026-12-27)

iPhone 14 Pro, iOS 27.2.1, Release. Every hitch ratio is 0. One metric is over its fail budget: launch to first frame,
335.6 ms (single launches 321 to 360) against 300. The same phone gave 322 for 1.0 on 2026-12-10 and 318 on 2026-12-21,
so the miss is not new; whether the last 14 to 18 ms are real is not proved.

| Date | SHA | Target | Launch ms | Field ms | Hitch ms/s | Gallery ms | Swipe ms | Last tab ms | Focus ms | Suggest ms | Link paint ms | Gallery tab ms | Close ms | Card close ms | New tab ms | Memory MB | Heavy hitch ms/s | Sheet drag hitch ms/s | Collapse hitch ms/s | Chat hitch ms/s | Close hitch ms/s | Card close hitch ms/s | OS | Result |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 2026-12-27 08:49 | 23337813f | device | 335.6 | 260.7 | 0 | 299.9 | 297.9 | 248.3 | 548.8 | 3.8 | 59 | 314.3 | 543.2 | 465.7 | 540.6 | 100.2 | 0 | 0 | 0 | 0 | 0 | 0 | iOS 27.2.1 (24B156) | FAIL |

## Launch, once more (2026-12-28, lane `launch-speed`)

Builds: `perf-baseline`, release 1.1.0 at `5847c0d20`, and the fix at `e434781a5`. iPhone Duo simulator, test Mac 1
alone, the builds in turn. "Hand-over" is the first frame given to the render server; "callback" is the display's
first callback after it, where `launch.firstFrame` and `launchMs` end. Differences come with 95% intervals.

### What had been added

- **The countdown card was asked for on the main thread**: 1.4 ms in the baseline, 7.4 in the release, 1.5 now
  (`50273030a`, `e27f5b2ae`; merged by `5dabe10bf`). Isolated test runs skip it, so `launchMs` never saw it.
- **The share folder's lookup**: 1.8 ms (`9799242d7`; merged by `3525c53ff`).
- **Work on becoming active**: the layout check (`6a293365f`; merged by `94e855155`) and the frameless check
  (`d2fcd3989`; merged by `acdd41b23`). They wait for the first frame now, as do the copied link's question and the
  spare rows.

### Started by the system, as a person starts it

Two runs, nine blocks of ten starts a build each; the first block of a run is set aside, as decided before. ms:

| | Run 1 | Run 2 |
|---|---|---|
| Hand-over, release against baseline | +4.6 (+3.2 to +6.0) | +4.4 (+3.2 to +5.7) |
| Hand-over, fix against baseline | -3.6 (-4.3 to -3.0) | -3.4 (-4.2 to -2.6) |
| Callback, release against baseline | +13.8 (+2.5 to +25.0) | +19.5 (+5.8 to +33.2) |
| Callback, fix against baseline | +2.5 (-12.0 to +17.1) | +6.4 (-8.4 to +21.2) |
| Callback, fix against release | -11.2 (-27.4 to +5.0) | -13.1 (-19.1 to -7.0) |

- **iOS's keyboard set-up falls before or after the callback**, and a start where it comes first is about 30 ms later.
  Inside each group the fix is not slower than the baseline: keyboard first +0.1 (-1.8 to +2.1), callback first -3.8
  (-4.3 to -3.1). The keyboard came first in 87 of 160 starts against 66 of 160: +13 points (-0.6 to +26.9), so the
  plain median of both runs is 215.2 against 197.7. The idea for it is in docs/polish-backlog.md, "Launch".
- **An earlier version of the fix was slower and was taken back.** It also moved the upkeep's set-up behind the first
  frame: callback +15.6 (+8.9 to +22.4) against the baseline, the keyboard first in 63 of 83 starts.
- **Fresh installs**, 25 a build: fix against baseline, hand-over +0.4 (-3.0 to +3.7), callback -1.0 (-9.0 to +7.0).

### On the glass

Twelve blocks, 96 starts a build, read from the simulator's screen; the reading slows the start.

| | Baseline | Release | Fix | |
|---|---|---|---|---|
| First picture | 250.6 | 254.8 | 244.5 | fix against baseline -6.2 (-7.7 to -4.2) |
| The opening's first moving frame | 580.2 | 811.0 | 797.6 | fix against release -13.4 (-16.1 to -12.4) |

The opening moves about 230 ms later than the baseline's because it was made anew (`ca45c736b`), not because of the start.

### Against the budgets (`scripts/perf-ab.sh`, fix against `perf-baseline`)

| Metric | Baseline | Fix | Difference | |
|---|---|---|---|---|
| `launchMs`, run 1 | 511.7 | 537.5 | +21.8 (+4.0 to +39.6) | slower |
| `launchMs`, run 2 | 436.9 | 470.6 | +43.9 (+0.9 to +86.9) | slower |
| `launchMs`, run 3 | 447.7 | 545.7 | +49.0 (-10.0 to +108.1) | inconclusive |
| `launchMs`, the three together | 499.7 | 536.6 | +38.3 (+17.8 to +58.7) | slower |
| Tap to search field | 258.2 | 258.9 | +0.2 (-2.8 to +3.3) | the same |
| Last tab's page | 359.2 | 361.2 | +1.5 (-10.5 to +13.5) | the same |
| Memory of ten tabs, MB | 66.0 | 69.7 | +3.4 (+0.4 to +6.3) | more; accepted on 27 December |

A longer run under the test runner, 120 starts a build, meant to be without log streaming: callback 423.1 in the
baseline, 468.8 in the release, 466.4 in the fix; fix against baseline +42.8 (+19.6 to +66.1). The simulator streamed
the log all the same, so it says nothing about streaming.

### Started with accessibility on

XCTest switches iOS's accessibility parts on in the app it starts. People who use VoiceOver, Voice Control or Switch
Control should get the same (not measured: VoiceOver did not run in the simulator). iOS then loads 76 bundles on a
thread of its own, soon after the app's first libraries. When that falls before the callback, the callback comes later.

- **In isolated starts** (`launchMs`'s own arguments, no test runner, no app logging) the loading moved before the
  callback at one merge, `f33926301` (perf-launch, 24 December). 18 counted starts a build; callback, and starts with the
  loading first: `perf-baseline` 255 ms, 0 of 18; the merge before it 264, 0 of 18; that merge 299, 18 of 18; the release
  304, 18 of 18. Another session had the baseline at 253 with 6 of 18.
- **Which of its changes does it is not known.** Four put back into the fix, one at a time and together, left
  the loading first: the early game controller, the pasteboard, the early layouts, the field's options (18 of 18 each). The colour
  conversion at its old place and the opening's own time note were not measured.
- **In ordinary starts that jump is not there.** An app used before, three tabs, no isolated-run switches: the loading
  comes first in all 18 starts of every build, the baseline's too. ms:

| | Baseline | Before `f33926301` | At `f33926301` | Fix |
|---|---|---|---|---|
| Hand-over | 178.5 | 195.5 | 186.8 | 185.1 |
| Callback | 227.6 | 250.5 | 238.7 | 237.2 |

- **Noted only:** in the isolated starts the callback was already 10 to 17 ms later than the baseline's at three merges
  before `f33926301`.

### With saved tabs, and what is left

An app used before, opened by the system, its own logging and accessibility off; 18 counted starts a build. The first
picture is then the last page with its address bar. The fix against the baseline, medians in ms:

| Saved tabs | Hand-over, baseline | Hand-over, fix | | Callback, baseline | Callback, fix | |
|---|---|---|---|---|---|---|
| 0 | 151.8 | 153.6 | +1.8 | 194.2 | 184.7 | -9.5 |
| 1 | 140.1 | 146.0 | +5.9 | 157.8 | 164.2 | +6.4 |
| 3 | 141.8 | 146.8 | +5.0 | 159.4 | 162.7 | +3.3 |
| 3, again | 140.9 | 145.3 | +4.4 | 159.4 | 163.1 | +3.7 |
| 30 | 136.6 | 143.4 | +6.8 | 157.8 | 166.2 | +8.4 |

- **It does not grow much with the number of tabs.** The runs further up had the fix's hand-over about 3.5 ms earlier than
  the baseline's: those starts had no saved tabs, and the app's logging was on.
- **Where the time falls:** 6.0 ms more before the hand-over with three tabs, 3.5 of them in the site's name, which the
  address bar draws itself since `71f423351`. **Cheaper drawing does not win it back**: with the line measured later the
  hand-over was 144.8, drawn without its own bitmap 146.4, both 145.2, against 145.3 for the fix and 140.9 for the
  baseline. The text system's first use is probably paid by whoever comes first; that is not proved.
- **Accepted by the owner on 29 December 2026 for 1.1**: with saved tabs the frame is handed over about 4 to 7 ms later
  than in the baseline. Not measured: the first picture on the glass with saved tabs, and the release itself there.

**After 1.1: a regular measure of the start a person has.** `launchMs` runs isolated, with no saved tabs, under XCTest's
accessibility parts, and iOS loads those before or after the callback by a margin of a few ms. A measure beside it should
start the app by the system, used before, with 0 and 3 saved tabs, accessibility and the app's logging off; set the first
block aside, count a fixed number of starts, and report the hand-over and the callback.
