# Site chat: handoff (hard stop, 2026-11-29 04:00 EST)

Everything for this feature is on branch `site-chat` (worktree `~/plainbrowser.site-chat`),
pushed to origin. Nothing is in `dev` or `main`, and nothing is deployed. The owner's rule: this
work stays on this branch until the owner says otherwise.

## Read first

- `docs/research/site-chat.md`: the plan, phases, decisions for the owner (section 12).
- `docs/research/site-chat-api.md`: the wire contract. Change it first, then code.
- `server/README.md`: the server, how to run and test it, the write-path rules.

## State of each piece

| Piece | Where | State |
|---|---|---|
| Server read path | `server/` | Done. Four Codex review rounds; the last says "No blocking findings remain." 237 tests passed and typecheck clean before its merge. |
| Thread keys | `Packages/PlainKit/Sources/BrowserCore/ChatKey.swift`, `PublicSuffixList*.swift`, `FixedChoices` "Chat" | Round-3 review fixes were committed by the implementer, then the lane was stopped at the hard stop. **Those fixes are not verified by me and not re-reviewed.** |
| Network client | `Packages/PlainKit/Sources/Chat/`, `BrowserCore/ChatModels.swift`, `FixedChoices` "Chat network" | Round-2 review fixes were committed by the implementer, then the lane was stopped. **Not verified by me and not re-reviewed.** |
| Interface, sign-in, posting | none | Not started. |

## The merged tree has not been built

The three lanes were merged into `site-chat` in the last minutes before the stop. Two conflicts
were resolved by hand, keeping both sides: `docs/decisions.md` (two appended entries) and
`FixedChoices.swift` (the "Chat" and "Chat network" sections). **Nobody has run `swift test` or
the server tests on the merged result.** First thing to do:

1. `cd Packages/PlainKit && swift test` and `zsh scripts/lib/check-isolation.zsh`.
2. `cd server && npm ci && npm test && npx tsc --noEmit`.
3. Known follow-ups from the merge: `ScriptedChat` computes page hashes with CryptoKit and should
   use the keys lane's hashing; `ChatKey.urlHash` was made internal in the keys lane's last
   round, so check what the client's stand-in can call. `Package.swift`'s "Foundation only"
   comment for BrowserCore is stale (it imports CryptoKit now).

## Reviews still owed (Codex, per `docs/workflow.md`)

The lane worktrees held the review files under `build/reviews/` (gitignored); they were removed
with the worktrees. What they said last:

- **Keys, round 3 (4 blocking):** a wildcard public-suffix label (`*.run.app`) could put a
  machine-made label in the site key; token exemptions let through short hex groups joined by
  hyphens, long hex words and a UUID before a file extension; all YouTube playlists shared one
  key; Amazon and Stack Overflow alternate addresses got two keys. The implementer's commits
  `9c4cec18`, `25f0d877`, `7d7734d0` claim to fix these. Owed: verify, then one narrow review.
- **Client, round 2 (blocking):** a decoder trap on a bad `seq`; corrupt known data accepted;
  a site string with a path could be sent; teardown left work running after `cancel()`; the
  subscription API was easy to misuse; the consumption recipe did not load before going live.
  The implementer's commits `3da042c7`, `53f7382d`, `0bcf6122` claim to fix these. Owed: verify,
  then the round-3 review.

Settled decisions the reviews must not reopen: the site is the registrable domain only; the page
rules are a filter and the user confirms the address before a page thread starts; the server
replays nothing on a live connection and the app reloads on every connect, dropping older pages.

## Next steps, in order

1. Build and test the merged tree (above). Fix what the merge broke.
2. Finish the two owed reviews; fix blocking findings.
3. Interface lane (plan sections 4 and 10): the Chat row through `ControlRules`, the sheet, the
   address shown before a page thread starts, `rel=canonical` and the password-field fact read
   from the page, `-PlainTestChat` UI tests, signposts, `chatOpenMs` budget, `matrix.sh --quick`,
   the design review on device screenshots, the perf gate on the Duo.
4. Phase 2 (plan section 9): sign-in, posting through the site's room, moderation, sharing.

## Waiting on the owner

- The domain for the server and share links (`FixedChoices.chatBaseURL` is `chat.invalid`;
  `CHAT_HOST` in `server/wrangler.jsonc` is a placeholder). The site cache needs a custom domain.
- Decisions 1 to 4 in plan section 12 were taken as "yes" from "start the work"; confirm.
- A lawyer's read of plan section 8 before any public build.

## Not done at the stop

- `docs/privacy.md` is not rewritten yet; it still says Plain has no account and no server.
- No simulator, device, perf or matrix run has happened for this feature: nothing has UI yet.
