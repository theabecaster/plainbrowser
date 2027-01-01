# Perf log

Where the app stands against `perf/budgets.json`, what is still open, and the rows the gate compares with. How to
run the gate and the A/B, and what each metric is: `docs/development.md`, "Perf gate" and "Perf A/B".

## How to read a row

`scripts/perf-gate.sh` adds one row per run at the end of this file, so the table stays last. Values are the median of
each test's iterations. A SHA that ends in `-dirty` had uncommitted changes.

- `device` rows come from the test iPhone and are held to the budgets. The ratchet compares a run with the last five
  passing `device` rows on the same iOS build.
- `sim` rows come from the claimed simulator. They show trends and are not comparable to the device budgets: under
  XCUITest a launch reads two to three times the device's, while animation and keyboard times read about the same. A
  `sim` run is compared with the last `sim` row on the same iOS build.
- `sim-ab` rows are written by `scripts/perf-ab.sh`: the pooled median of all rounds, base and candidate, with the
  verdicts in the result cell. The gate does not read them.

`n/a` is a metric the run did not measure. Rows older than a column are shorter. Keep the last `sim` row and the last
passing `device` rows of an iOS build when you shorten the table: the gate reads them.

## Where 1.1.0 stands against `perf-baseline`

Simulator, 1.1.0's code against the tag. Everything not named here reads the same or faster.

| What | Against the baseline | State |
|---|---|---|
| A tap on the address to the keyboard at rest | about +16 ms | Known cost: the page hands its keys over, and the address is selected whole |
| New Tab to the keyboard at rest | about +13 ms | The same cause |
| Memory with ten tabs | +3.4 to +4.2 MB | Accepted by the owner: spread over the new screens, no single cause |
| First frame handed over, no saved tabs | same or 3 ms earlier | |
| First frame handed over, saved tabs | +4 to +7 ms | Accepted by the owner for 1.1. About 3.5 ms of it is the site's name, which the address bar draws itself. It does not grow much with the number of tabs |
| `launchMs` | about +38 ms | Only under the test runner, see below |

On the test iPhone (an iPhone 14 Pro) the launch reads 318 to 336 ms, over the 300 ms budget, which was set on the
iPhone Duo. Every other metric is within its budget there. Whether that phone needs a line of its own is open.

**Why `launchMs` is slower and a person's start is not.** XCTest switches iOS's accessibility parts on in the app it
starts, and iOS loads them on a thread of its own. When that falls before the display's first callback, where
`launchMs` ends, the callback comes later. Since the merge `f33926301` it falls before it in nearly every isolated
start; which of its changes does it is not known. In ordinary starts it does so in the baseline too.

**The keyboard's set-up is a second coin toss.** iOS finishes it just before or just after the same callback, and a
start where it comes first is about 30 ms later. Compare like with like before you call a launch slower. An idea to
end the race is in `docs/polish-backlog.md`, "Launch".

## Open

- **A regular measure of the start a person has.** `launchMs` runs isolated, with no saved tabs, under XCTest's
  accessibility parts. A measure beside it should start the app by the system, used before, with 0 and 3 saved tabs,
  accessibility and the app's logging off. Set the first block aside, count a fixed number of starts, and report the
  hand-over (first frame given to the render server) and the callback.
- **Chat gallery, a pin's landing.** Some runs show a second group of landings at 8.2 to 8.6 ms, just at one 120 Hz
  frame. Try first: clear `pinActionElapsedForTest` on every landing path.
- **Chat gallery under Hide Media.** One apply turn of a pin's move was measured at 9.15 ms.
- **`ReactorsCostTests`** misses its limit when the test Mac is fully loaded, and passes alone.
- **Parked limits in `ChatGalleryCostTests`.** They hold at 25 ms until the gallery's landing is split further.

## Server

| Date | What | Before | After |
|---|---|---|---|
| 2026-12-31 | Writes to the day's shared count of history bytes, for one page | 2 | 1, and none for a page without records |
| 2026-12-31 | Commits that hold the database's one notification lock through a disk sync, for one text | each that wakes somebody | none |

## Runs

| Date | SHA | Target | Launch ms | Field ms | Hitch ms/s | Gallery ms | Swipe ms | Last tab ms | Focus ms | Suggest ms | Link paint ms | Gallery tab ms | Close ms | Card close ms | New tab ms | Memory MB | Heavy hitch ms/s | Sheet drag hitch ms/s | Collapse hitch ms/s | Chat hitch ms/s | Close hitch ms/s | Card close hitch ms/s | OS | Result |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 2026-12-04 19:15 | 8b89379 | sim | 748.7 | 330.3 | n/a | 299.8 | 292.3 | 561.3 | 487 | 4.7 | 52 | 301.6 | n/a | n/a | 487 | 52.5 | n/a | iOS 27.2 (24B91016s) | pass |
| 2026-12-08 00:31 | 4d095ef0 | device | 244.2 | 200.2 | 0 | 324.5 | 312.1 | 254.7 | 532.9 | 4.3 | 61 | 310.5 | n/a | n/a | 538 | 67.9 | 0 | iOS 27.3 (24C5058a) | pass |
| 2026-12-10 18:43 | e68259da7 | device | 322 | 254.7 | 0 | 317.1 | 291 | 232.3 | 533.3 | 6 | 62 | 305.8 | n/a | n/a | 549.3 | 92 | 0 | 0 | 0 | n/a | n/a | n/a | iOS 27.2.1 (24B156) | FAIL |
| 2026-12-21 00:10 | 96a25589f | device | 318 | 260.9 | 0 | 291.5 | 295.9 | 230.2 | 533.7 | 8 | 60 | 308.1 | 543.5 | 465.1 | 548.2 | 99.2 | 0 | 0 | 0 | 0 | 0 | 0 | iOS 27.2.1 (24B156) | FAIL |
| 2026-12-27 08:49 | 23337813f | device | 335.6 | 260.7 | 0 | 299.9 | 297.9 | 248.3 | 548.8 | 3.8 | 59 | 314.3 | 543.2 | 465.7 | 540.6 | 100.2 | 0 | 0 | 0 | 0 | 0 | 0 | iOS 27.2.1 (24B156) | FAIL |
