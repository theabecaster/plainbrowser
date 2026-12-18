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

Worktrees: team-fix-flows (this), team-fix-flows-run (detached, queue runs). Proof: ~/plainbrowser/build/team-fix-flows-proof/.
