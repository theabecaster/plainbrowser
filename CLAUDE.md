@AGENTS.md

## Claude Code

- Before you call a UI change done, view the device or simulator screenshots with the Read tool.
- Build features with the subagent loop in `docs/workflow.md`: implement, verify on simulators (the device comes last), run code/perf and design reviews, then iterate. Every test run goes through `scripts/check.sh` (`docs/testing.md`), for you and for every subagent. Reviews always run on Codex (`codex exec`), never on Claude subagents.
- Give subagents the rules in AGENTS.md. Have them work in their own worktree, and merge their work into `dev` only after review.
- Clean up after yourself and after every subagent you start. Before you finish, check that no simulators, build or test files, worktrees or branches you or they created are left behind.
