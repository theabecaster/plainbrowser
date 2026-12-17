# fix-duo-mixed-layout (hotfix lane, 2026-12-17)

Owner (b98/b99, Duo outer, 10:57): the system's vertical bar AND the bottom pill at once, the pill
too wide and under the bar; a trip to the background fixed it. Screenshot:
build/fix-chat-list-scroll-proof/owner/duo-outer-mixed-layout-1057.png.

## Reading of the screenshot
Pill ~96...453 pt on a 466 pt screen whose page ends at ~381 (bar column 85 pt on the right): the
pill fills a lane of ~80...466, i.e. a lane laid out when the bar's column was not on the right
(safe.right 0). The panes follow the safe area by constraints; the lane is set by code
(`applyDuoLayout`), which returned early whenever `DuoLayout` equalled the previous one.

## Commits
- 597e31e4d: `-PlainPaneProbe` reports bar mode, lane (applied vs wanted), pill, isResizing;
  UI test DuoReturnLayoutTests (Duo + TEST_RUNNER_PLAIN_DUO_STEPS=1; job script
  build/fix-duo-mixed-layout-proof/duo-steps-job.zsh presses Device Hub turns/folds).
- 6a293365f, bea12a319, 1148c9b10: fix: ensured resize end, bar mode re-derived each pass, lane reconciled when the layout
  is unchanged, relayout on scene active; unit tests ShellUITests/StaleLayoutTests.

## Runs (build/fix-duo-mixed-layout-proof/)
- red-597e31e4d/: dev + probe, Duo outer, 8 Device Hub steps (turns active/away, fold open/close
  away): all consistent, PASSED. Not reproduced. Normal pill 12...370 in lane 0+382; owner's pill
  ~96...453 = lane 84...466, i.e. a lane from a moment with the bar's 84 pt column on the LEFT
  (upside down). Device Hub cannot turn the Duo upside down (R,R gave landscape).
- red-unit-81233e6d4.log: fix taken out (RED ONLY commit, never merge): StaleLayoutTests 5 of 6 fail.
- tier1-1148c9b10.log: tier 1 on the fix. green-1148c9b10-outer/-inner: Duo proof on the fix.

## Cleanup owed
Worktrees fix-duo-mixed-layout, fix-duo-mixed-layout-run (+ branches once merged).
