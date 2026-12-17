# motion-completions (lane) handoff

Branch motion-completions (worktree .claude/worktrees/motion-completions); frozen run tree
motion-completions-run. Proof/logs: ~/plainbrowser/build/motion-completions-proof/.

Done (commit 155c9a979 + merge of origin/dev + 89220529e test-sleeps baseline fix):
- DesignSystem/MotionEnsured.swift: Motion.ensured(spring|within) — required completion runs at
  the bridge's call or at settling + 0.25 s, once.
- 50 call sites wrapped; 4 cosmetic marked; Share site allow-listed (other lane owns it).
- scripts/lib/bridged_completion_lint.py + allow.txt, wired into scripts/check.sh.
- Tests: DesignSystemTests/MotionEnsuredTests.swift. Docs: decisions.md "Bridged completions", ui-motion.md 4.3.
- dev's check.sh was red on test_sleeps (ReopenDeletedDMTests); baseline line added in its own commit.

Owed: build job (mac2), tier-1 run (packages + narrow UI list), Codex round 1, READY report.
Cleanup: worktrees motion-completions(-run), lanes ~/plain-lanes/motion-completions-run on the test Macs.
