# team-fix-flows (Plain Team phase 2: troubleshooting flows, known problems)

Brief: build/lead lane brief (2026-12-17); docs/research/team-app-knowledge-plan.md part 2 ("As built" note), docs/decisions.md last entry.
Base: origin/team-retrieval-98 32ad285aa + origin/team-runner-speed 55fc2b4cb + origin/dev 69f2c4efe (merge b6556d6ae). Both held branches are in this one.

Built:
- 12 flows, docs/help/fix-*.md (kind fix); help_build.py compiles the marks; help-lint rule 10; Swift HelpArticle.Kind.fix (a problem kind on the phone).
- Retrieval: a flow rides along beside 3 articles; flows outside BM25's statistics (assist/bm25.go).
- Flow state on assist_turns (flow, flow_asked); server ends a flow after 4 questions with the flowEnd line (assist/flow.go, check.go, service.go).
- Prompt: Troubleshooting section; kind="fix" on flow articles; <flow> and <known> blocks.
- Known problems: report_groups.title (migration 10), feedback group confirm --title / group title / group list, team_known.go, assist/known.go, evalgate last-known.json, team_aigate.go.
- Eval: cases/fix.jsonl (65 rows), runner offer/flow checks, -suite known -known-titles -record-known (canned replies only in tests), check_cases.py --fix.

Not run (by brief): any eval that calls the model or records. The lead runs smoke, retrieval, notes on dev, then -suite known once a title exists.
Go tests ran through the local queue: workdesk unreachable (Tailscale timeout; LAN host key changed, likely booted into Windows).

Results (6e992edf8): Go tests all packages ok (local queue); check.sh --lint ok; tier 1 (mac1) PASS but 1 FLAKY: PlainUITests/ImportCaptureTests/testImportFromSettingsShowsInFavoritesAndHistory (failed, then passed alone; unrelated); offline retrieval: existing cases 935/952 (98.2 %, same as base), flow rows 62/63, all 997/1015 (98.2 %, baseline re-recorded). Codex round 1: fix first; fixed items 2,4,5,7,8,9,11,12,13,15,16,17; open for the lead: 1 (known titles certified on help-dev like the smoke record), 3, 6 (same-account concurrency), 10 (3 a minute cap vs fast flows).
Worktrees: team-fix-flows (this), team-fix-flows-run (detached, queue runs). Proof: ~/plainbrowser/build/team-fix-flows-proof/.

Round 2 (lead 2026-12-18 and owner decisions 03:10), commits 774f141eb, 8715f145b, e9e492e71:
- Cap counts what the reply does: an answer that still asks (sentence ending in ?, quotes allowed) and a device ask each use a flow question; after the 4th no question goes from any model kind (end questions dropped; question-only, a question before other words, or a device ask = flowEnd). Scripted asks count too (evalFlow).
- Atomic per thread: the write transaction re-reads the open flow (flowWrite.still); moved = Check again from the new count, at most 3 times. Follow-ups use the ask's flow or the same flow walked further (followFlow).
- Owner: 6 questions a minute while a flow is open (DefaultFlowPerPersonMinute), flowEnd "Best to send this one to the team: tap Send to the Team." / "Mejor mandárselo al equipo: toca Send to the Team.", DefaultEvalMonthlyUSD 10.
- Codex r2 (codex-r2.log in proof): fix first, all 6 items fixed. Still open: (1) known titles certified on help-dev, (4) budget decision now made (eval cap).
