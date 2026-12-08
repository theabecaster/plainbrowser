# Build workflow: implement, verify, review, iterate

Each feature or milestone goes through one loop. The loop stops when the work passes every gate and both reviewers have no blocking findings, or after 3 review rounds, whichever comes first.

## Roles

- **Lead** (the main session): writes the brief, runs the gates, decides what counts as blocking, merges. Only the lead installs on the Duo and runs the perf gate, so the single device is never contended.
- **Implementer** (one per feature, in its own worktree off `dev`): builds the feature and fixes findings. Commits to its branch.
- **Code and performance reviewer** (Codex, fresh each round): reads the diff against AGENTS.md, the architecture rules and the perf numbers. Looks for main-thread work, extra layout passes, state with more than one owner, layering breaks, leaks and missing signposts.
- **Design reviewer** (Codex, fresh each round): looks only at the device result. It compares screenshots of both Duo screens and of a regular iPhone simulator, plus frames from a screen recording of each interaction, against `docs/ui-reference.md` and the motion table in the plan. Looks for alignment, spacing, chrome that shouldn't be there, wording, motion timing, and fold behavior.

All reviews run on Codex, never on Claude subagents. Reviewers get the brief, the diff or the captures, and the rules. They never see the implementer's reasoning or the other reviewer's findings, so their reviews stay independent.

## Review commands

Run both from the feature's worktree, with output to files under `build/reviews/` (gitignored):

- **Code and performance:**

  ```
  codex exec -s read-only -o build/reviews/code-<round>.md "Review the changes in \`git diff dev...HEAD\` (run it). <brief + AGENTS.md rules + perf numbers; tag each finding blocking or polish with file:line>"
  ```

- **Design:**

  ```
  codex exec -s read-only -i <screenshot>... -i <frame>... -o build/reviews/design-<round>.md "<brief + docs/ui-reference.md + motion rows; tag each finding blocking or polish>"
  ```

## The loop

1. **Brief.** The lead writes acceptance criteria: what the user does, what they see, the motion spec rows involved, and the budgets that apply.
2. **Implement.** The implementer builds the feature with tests and signposts. It runs `scripts/check.sh` (tier 1: the package and UI tests its change touches, on a test Mac) every fix round and, for a UI change, `scripts/matrix.sh --quick` for the screens it touches (`--rows` and `-only-testing:` narrow it) before handing back, with the contact sheets' folder. Test rules: `docs/testing.md`.
3. **Verify.** The lead runs `scripts/check.sh --merge` (tier 2), installs on the Duo when it's reachable, runs the perf gate when `check.sh --merge` says app sources changed (since 2026-12-04 the simulator A/B, `scripts/perf-ab.sh origin/dev`: it blocks on a metric worse beyond its margin, exit 1, or still inconclusive, exit 4; test-, script- and doc-only changes skip it; `scripts/perf-gate.sh --device` runs once at the end, in the device pass), and captures screenshots (`scripts/shot.sh`) and a short screen recording of each new interaction (`xcrun devicectl device capture screen-record`, frames extracted with `ffmpeg`). The lead reads the matrix's contact sheets (`<out>/sheets/`): a screen that is wrong on any row is a failure. Any failure goes straight back to the implementer, without a review round.
4. **Review.** The two Codex reviews run in parallel. Each finding is tagged **blocking** (wrong behavior, a budget miss, a rule break, or something that visibly looks or feels off) or **polish**.
5. **Iterate.** The implementer fixes all blocking findings, plus polish items that are cheap. Then go back to step 3. Each later round reviews only what changed.
6. **Land.** Merge into `dev` and push. CI runs tier 2 again on the push to `dev`. Before a TestFlight release, run `scripts/check.sh --all` (or read last night's CI run) and `scripts/matrix.sh --full` when the machine allows, and read its sheets. The perf scripts add their rows to `docs/perf-log.md` themselves. Leave the build installed on the Duo, and ship it to TestFlight with `scripts/testflight.sh` (one or two lines of notes on what changed). Cookie banner rules get fixes almost daily: `scripts/testflight.sh` runs `tools/autoconsent/check.sh` first and warns when the bundled autoconsent is behind npm's; then bump the pin in `tools/autoconsent/package.json`, run `npm ci && npm run build` there, run CookieBannerTests, and land that before the release. Remove the worktree, the branch, and any simulators and captures the loop created.

## The perf gate while the Duo is away (2026-12-04)

The owner keeps the Duo for the end. Until then the gate is `scripts/perf-ab.sh <base> [<candidate>]`:
both builds measured in alternating rounds on one simulator of one test Mac, which it holds alone
while measuring (docs/research/sim-accuracy.md). The device gate and every other device-only check
wait for the device pass, run once when the owner offers the Duo (`docs/device-matrix.md`, "Device
pass"). Never block a lane on the device.

## Keeping it lean

- Small, mechanical changes (copy, one-line fixes) skip the review step and go through the gates only.
- Polish findings that remain after round 3 go to `docs/polish-backlog.md`, not into more rounds.
- Briefs, findings and fixes stay short: a list, not an essay.

## The `Parity:` trailer

Every commit says whether Android needs the same change, in one trailer line at the end of its message:

- `Parity: Android needs this` when the commit changes what the app does (behavior, wording, a rule, a server contract the app uses).
- `Parity: iOS only` when it changes behavior that is iOS's own (a UIKit or WebKit fix, an iOS API).
- `Parity: none` when nothing the user sees or the server answers changes (docs, tests, scripts, refactors).
