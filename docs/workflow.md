# Build workflow: implement, verify, review, iterate

Each feature or milestone goes through one loop. Reviews are lean: one Codex round by default. The loop stops when the work passes every gate and the reviewers have no blocking findings. Fixes to blocking or security findings get reviewed again. When 3 rounds do not converge, simplify the design or split the change instead of patching on.

## Roles

- **Lead** (the main session): writes the brief, runs the gates, decides what counts as blocking, merges, and runs the perf A/B and the device gate, so neither is contended.
- **Implementer** (one per feature, in its own worktree off `dev`): builds the feature and fixes findings. Commits to its branch.
- **Code and performance reviewer** (Codex, fresh each round, adversarial: the change is broken until the code proves otherwise): reads the diff against AGENTS.md, the architecture rules and the perf numbers. Looks for main-thread work, extra layout passes, state with more than one owner, layering breaks, leaks and missing signposts.
- **Design reviewer** (Codex, fresh each round): looks only at the result on screen. It compares screenshots of both Duo screens (simulator) and of a regular iPhone simulator, plus frames from a screen recording of each interaction, against `docs/ui-reference.md` and the motion table in the plan. Looks for alignment, spacing, chrome that shouldn't be there, wording, motion timing, and fold behavior.

All reviews run on Codex, never on Claude subagents. Reviewers get the brief, the diff or the captures, and the rules. They never see the implementer's reasoning or the other reviewer's findings, so their reviews stay independent.

## Review commands

Run both from the feature's worktree, with output to files under `build/reviews/` (gitignored). Reviews always run on Codex, never on Claude subagents.

- **Code and performance:**

  ```
  codex exec -m gpt-6.3-astra -s read-only -o build/reviews/code-<round>.md "Review the changes in \`git diff dev...HEAD\` (run it) as an adversarial reviewer: find what breaks, leaks, regresses or confuses a user; default to broken unless the code proves otherwise. <brief + AGENTS.md rules + perf numbers; tag each finding blocking or polish with file:line>"
  ```

- **Design:**

  ```
  codex exec -m gpt-6.3-astra -s read-only -i <screenshot>... -i <frame>... -o build/reviews/design-<round>.md "<brief + docs/ui-reference.md + motion rows; tag each finding blocking or polish>"
  ```

## The loop

1. **Brief.** The lead writes acceptance criteria: what the user does, what they see, the motion spec rows involved, and the budgets that apply.
2. **Implement.** The implementer builds the feature with tests and signposts. It runs `scripts/check.sh` (tier 1: only the package and UI tests its change touches, on a test Mac) every fix round and, for a UI change, `scripts/matrix.sh --quick` for the screens it touches (`--rows` and `-only-testing:` narrow it) before handing back, with the contact sheets' folder. Test rules: `docs/testing.md`.
3. **Verify.** The lead reads the lane's targeted test results and captures screenshots and a short screen recording of each new interaction on a simulator (frames extracted with `ffmpeg`), kept in `build/<branch>-proof/`. The perf A/B waits for the end of the work (see "Perf and devices"). The lead reads the matrix's contact sheets (`<out>/sheets/`): a screen that is wrong on any row is a failure. Any failure goes straight back to the implementer, without a review round.
4. **Review.** The two Codex reviews run in parallel. Each finding is tagged **blocking** (wrong behavior, a budget miss, a rule break, or something that visibly looks or feels off) or **polish**.
5. **Iterate.** The implementer fixes all blocking findings, plus polish items that are cheap. Then go back to step 3. Fixes to blocking or security findings get another review round, of only what changed. After 3 rounds that do not converge, stop patching: simplify the design or split the change.
6. **Land.** Merge into `dev` and push. CI runs tier 2 again on the push to `dev`. `scripts/check.sh --all` and `scripts/matrix.sh --full` run once per release, on the release branch (`AGENTS.md`, "Git"); the lead reads the sheets. The perf scripts add their rows to `docs/perf-log.md` themselves. Before the push, `scripts/tf.sh before` says whether it makes a TestFlight build and whether the server must be promoted first; read the help's changes (`scripts/help-build.sh --diff`), because the merge approves them. The push makes the build by itself (`docs/development.md`, "TestFlight"), and its text for testers comes from `docs/help/releases/next.md`. Then `scripts/tf.sh status`, `scripts/tf.sh phone`, and pull `dev`: the pipeline commits the build's note there. The perf A/B never holds a release. Cookie banner rules get fixes almost daily: run `tools/autoconsent/check.sh` before a release; it warns when the bundled autoconsent is behind npm's; then bump the pin in `tools/autoconsent/package.json`, run `npm ci && npm run build` there, run CookieBannerTests, and land that before the release. Remove the worktree, the branch, and any simulators and captures the loop created.

## Perf and devices

- **Perf never holds a release.** The check is `scripts/perf-ab.sh perf-baseline`: the candidate
  against the tag `perf-baseline` (not `origin/dev`, not the last release), both builds measured in
  alternating rounds on one simulator of one test Mac, which it holds alone while measuring
  (docs/research/sim-accuracy.md). It runs alongside the merge and the TestFlight build. A metric
  worse beyond its margin (exit 1) or still inconclusive (exit 4) gets a quick follow-up build that
  fixes it, so nothing slower stays on `dev`. Test-, script- and doc-only changes skip it.
- **Simulators first, the device last.** Perf and the A/B run on simulators. The device gate,
  `scripts/perf-gate.sh --device`, and the other device-only checks run once, at the end of a body
  of work (`docs/device-matrix.md`, "Device pass"). Never block a lane on the device.
- **Which device.** The spare test iPhone (an iPhone 14 Pro) wired to the owner's Mac, through the
  queue's `device` host. The owner's own Duo is never used unless he says it is free; then Plain Dev
  only, launched silently, no settings changed, nothing deleted.
- **Every job goes through the queue.** Builds, tests and perf run on the test Macs through
  `~/.claude/scripts/plain-remote.zsh` (`docs/development.md`, "Test Macs").

## TestFlight hotfixes

A bug that TestFlight testers hit gets a small lane of its own: the fix, then `dev`, whose push
makes the TestFlight build. It skips the queue of bigger work; the perf A/B follows it as usual.

## Branches

The release process is in `AGENTS.md`, "Git" (its new form, owner, 2026-12-28, from the version after 1.1.0).
Where things stand (owner, 2026-12-23):

| Branch | Holds |
|---|---|
| `main`, tag `v1.0` | What is in production: 1.0, released 2026-12-22, build 2612220022 |
| `release/1.0.0` | The same commit; closed |
| `dev` | The next release, `1.1.0`: features and bug fixes; TestFlight builds |

There is no 1.0.1: its fixes are in `dev` and ship with 1.1.0. `release/1.1.0` is cut from `dev` when the
owner says it is ready. The number says what changed: the middle one goes up for a release with new
features, the last one for bug fixes alone, the first for a new kind of Plain (2.0.0). After a release
`dev` carries a higher version than any release branch. TestFlight also got builds called 1.0.1 on
2026-12-22 and 2026-12-23; none went to the App Store.

## Keeping it lean

- Small, mechanical changes (copy, one-line fixes) skip the review step and go through the gates only.
- Polish findings that remain after the last round go to `docs/polish-backlog.md`, not into more rounds.
- Briefs, findings and fixes stay short: a list, not an essay.

## The `Parity:` trailer

Every commit says whether Android needs the same change, in one trailer line at the end of its message:

- `Parity: Android needs this` when the commit changes what the app does (behavior, wording, a rule, a server contract the app uses).
- `Parity: iOS only` when it changes behavior that is iOS's own (a UIKit or WebKit fix, an iOS API).
- `Parity: none` when nothing the user sees or the server answers changes (docs, tests, scripts, refactors).
