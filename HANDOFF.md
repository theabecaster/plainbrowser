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
- (next) fix: ensured resize end, bar mode re-derived each pass, lane reconciled when the layout
  is unchanged, relayout on scene active; unit tests ShellUITests/StaleLayoutTests.

## Runs
- build-597e31e4d.log, red-597e31e4d/ (Duo steps on dev code + probe).

## Cleanup owed
Worktrees fix-duo-mixed-layout, fix-duo-mixed-layout-run (+ branches once merged).
