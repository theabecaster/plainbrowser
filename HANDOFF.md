# chat-details-design (lane, 2026-12-18)

Head: 3d6b94f62 (branch chat-details-design, from origin/dev 614f7e919). Frozen run worktree: ../chat-details-design-run (branch chat-details-design-run; delete when done).
Proof: ~/plainbrowser/build/chat-details-design-proof/ (before/, after1/ = 658cdf55f, after2/ = 3d6b94f62; runs/ logs).
Design + research + audit: docs/research/chat-details-design.md.

Done: thread title leading after Back (ChatHeaderView.setTitleView, HeaderButton hit reach); Info: no "Info" word (name in bar on scroll), photo badge, pencil on name field, Mute/Hide Media tiles, compact header decided in viewIsAppearing, header/tiles flush margins. Tests: ChatHeaderTitleTests updated, ChatInfoLayoutTests new, ChatDetailsCaptureTests new.
Owed: after2 sheets read, tier 1 (t2.log), lint, Codex round, side-by-side sheets, report to lead with words.
