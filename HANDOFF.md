# fix-team-thread-hidden (hotfix lane)
Bug: Plain Team chat deleted, started again from New Message; open Messages list never shows it until background/foreground.
Cause: MessagesServiceModel.conversations read teamChats[id].chat.entries; teamChats is @ObservationIgnored and the chat is made after the list read, so the list never tracked entries. After relaunch no chat existed: row hidden until opened.
Fix: observed teamAsked (watchTeamEntries), startTeamChatForList for cleared empty team DMs. Commits 8ef6da92c (red test), 09d4d0255 (fix), bb52d57a3 (state rules), 02ff87746 (Codex r1).
Run worktree: .claude/worktrees/fix-team-thread-hidden-run (detached at 02ff87746, lane-fix.patch untracked). Remote lane folders: fix-team-thread-hidden-build, -rg, -run.
Proof: ~/plainbrowser/build/fix-team-thread-hidden-proof/
