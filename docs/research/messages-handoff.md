# Messages: handoff to implementation (2026-12-04)

Planning is finished. Nothing is built. Everything lives on branch `messages` (worktree
`~/plainbrowser.messages`, made with worktrunk), pushed to origin. Nothing merges into `dev` or
`main` until the owner says so.

## Read, in order

1. `docs/research/messages.md`: the plan (revision 3). What, why, owner decisions (§3), product
   shape, chat features, platforms, Passport, architecture (Go server, encryption, the app),
   privacy, safety, phases (§12), specs to write (§13), proofs (§14), review history (§16).
2. `docs/research/messages-placement.md`: the UX plan. Where Messages lives, flows, signed-out
   behavior, sign-up in the intro, permissions, the string and motion inventories, "felt, not
   told", things we will not do, device proofs (§12).
3. `docs/research/messages-notifications.md`: notification design. Rows, sound, precedence,
   clearing, the contract table (moves to `messages-api.md`), accepted limits (§9), tests and
   proofs P1 to P13.

## Owner decisions (all 2026-12-04, recorded in the plan)

- Messages is the evolution of site chat. Site chat (branch `site-chat`) constrains nothing and
  its TypeScript server is not reused.
- Server in Go (never TypeScript; owner wants type-safe, thread-safe languages). Railway: Go
  service, Postgres with point-in-time recovery, a storage bucket. One server dependency (`pgx`).
- No dependencies in the app. Study open-source projects (Signal-iOS, Telegram-iOS, Matrix) for
  mistakes they fixed; never depend on or copy GPL code.
- Privacy promise rewritten as in plan §3.1. End-to-end encryption from version 1 (pairwise
  per-device HPKE, plan §8), external review before any public build.
- Unread: app-icon badge and a "2 new" text caption on the Messages chip, counting messages; no
  badge anywhere else. The server keeps per-device read positions and computes the badge.
- Domain: `plainbrowser.com` (the owner buys it). Server `api.plainbrowser.com`; links and
  passkeys on `plainbrowser.com` (`/@handle`).
- Name: "Messages". Described only as messaging; no copy about cards, posts or how it feels.
  Features are never hidden: the Messages chip shows for everyone; signed out it opens the
  Passport screen.
- Sign-up: optional Passport step in the intro, Sign in with Apple or passkey, then a handle.
  Nothing outside Messages ever mentions an account. No nags, no tips.
- Plain appears in every app's share sheet (Share extension) to send to Messages.
- Notifications: smart, never bunched, never missed (notification doc). Group mute = mentions and
  replies only; muted DMs silent. Apply for the notification-filtering entitlement.
- Text: every string answers a user need, concise; motion and symbols carry what text need not,
  never unclear.

## Where things stand

- **Phase 0 is next** (plan §12): the specs of §13 (protocol, auth, wire, storage, moderation,
  deletion and restore), each with a Codex adversarial review; the proofs of §14 and the UX and
  notification device proofs; the Railway `dev`/`prod` projects; Apple capabilities on both bundle
  ids; the filtering entitlement request. Phase 0's exit conditions are in §12.
- **Owner's own steps:** buy `plainbrowser.com`; Railway account access; Apple Developer account
  steps (only the lead does account steps).
- **Waiting on others:** the GRDB replacement (worktrees `own-sqlite*`). Never touch it or
  `Storage` while it runs. The Messages storage contract (§13.4) is agreed with that work.
- **Reviews done:** plan, 2 Codex rounds; UX, 2 rounds; notifications, 2 rounds. All blocking
  findings fixed or written down as accepted limits. No third rounds were run.

## Research facts worth not re-deriving

- Instagram, checked live 2026-12-04: Open Graph works logged out (no `og:video`); image links
  expire in about 5 days, video links in about 2; tokenless Meta oEmbed returns only blockquote
  HTML; `/embed/captioned/` played a reel inline in WKWebView (macOS) with `MEASURE` height and no
  wall; the full site shows an "Open Instagram" modal. Extracting the video file breaks Meta's terms.
- TikTok `player/v1` needs a host page and a real tap; loaded directly it returns
  TOO_MANY_REQUESTS. YouTube needs the host page's Referer (error 153 otherwise). Never
  script-click YouTube.
- Railway: event streams pass unbuffered; requests end after 15 minutes and after 5 minutes with
  no data (heartbeat every 25 s, roll over at 14 minutes). Buckets: $0.015/GB-month, free
  operations and egress, no lifecycle rules. Postgres point-in-time recovery about 4 weeks.
- Apple ignores universal links for apps with the default-browser entitlement, so Passport links
  route inside Plain and through `plainbrowser://`.
