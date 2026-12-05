# Messages phase 1: seams, merge order and integration (overnight build)

Status: plan, 2026-12-05, branch `msg-p1-plan` (from `messages` at 00caffbc). Planning only.
Goal by morning: the owner installs Plain Dev from `messages` (Release, fresh install, dev
server) and reviews the whole experience; the chat design is approved before any TestFlight.

Nine lanes run, all branched from `messages`. This file is the lead's sheet for joining them:
who owns each seam, the merge order and its conflict hotspots, the test batch after each wave,
the dev deploy, and what no lane covers.

## 1. Lanes and their files

| Lane | Owns |
|---|---|
| `intro-glyph-fix` | `Soundtrack/*`, `FeatureUI/Intro/*`, Settings > Music (`SettingsView.swift`, `SettingsModel.swift` hunks) |
| `intro-live-music` | The re-recorded stems and score, `scripts/make-soundtrack.sh` |
| `msg-core` | `Sources/Messages/`: `MessagesDatabase` on PlainSQLite, network client, event stream, queue and ack, outbox, sync, trust-snapshot writer, `MessagesService`, `preview()`, `CardBuilder.swift` |
| `msg-ui` | `FeatureUI/Messages/`, shell entry (page sheet chip and Send row, side pane section, phone surface), list, conversation, composer, cards, post frame (lifts `WebViewPool+Embeds.swift` and `BrowserCore/Proofs/*` out of DEBUG), group info |
| `msg-passport` | `FeatureUI/Passport/`: Sign in with Apple, passkey, handle, Passport, QR and link, friends and requests, Share Plain and invite, Delete Account; SIWA and associated-domains lines in `project.yml` and `Plain/Plain*.entitlements` |
| `msg-update-intro` | Update-intro mechanism (`UpdateIntros.swift`, presentation) and `messages-2026-12` |
| `msg-push` | `PlainNotifications/` (NSE), `PlainShare/` (Share extension), push registration, communication notifications, inline reply, handoff records, their `project.yml` target blocks |
| `msg-safety` | Block, report, ban and limit wording, the Blocked list, "Settings > Messages", moderation server changes |
| `site-comments` | `FeatureUI/SiteComments/` (out of DEBUG), `CommentsClient`, `CommentHost`, `server/internal/comments/` and its migration |

## 2. Seams and who owns them

| Seam | Owner | Rule for the others |
|---|---|---|
| `MessagesService` API | `msg-core` | Consumers declare a narrow protocol of their own and build against a fake; after `msg-core` merges, the consumer adds `MessagesService+<Lane>.swift` in its own module. `msg-core` does not reshape its API mid-night for them |
| Session token, device keys, account key in the Keychain | `msg-core` (through `MessagesCore.KeychainSecretStore`) | `msg-passport` writes through `msg-core`; `msg-push` reads with `SecretStoreProcess` of its extension; nobody adds a Keychain call outside the allowlisted file |
| Trust snapshot file (App Group) | `msg-core` writes; `msg-push` reads (NSE, Share) | Format is `MessagesCore.TrustSnapshotFile`; no lane changes it |
| Handoff records (protocol §14, storage S6.20–S6.22) | `msg-push` owns the record format, `flock` and Save for Later, in a storage-free module both processes link | `msg-core` owns the app's import transaction and calls the record store at idle and on foreground |
| `Package.swift` | Lead | Lanes only append their own target and test-target blocks |
| `project.yml` | Lead resolves | `msg-passport`: app capabilities lines. `msg-push`: the two extension target blocks and their entitlements files. Nobody else edits it |
| `Plain/Plain*.entitlements` | `msg-passport` | `msg-push` hands the lead `keychain-access-groups` (one group for app, NSE, Share) and `com.apple.developer.usernotifications.communication`; the lead adds them after `msg-passport` merges |
| `PageSheet.swift`, side pane, `BrowserViewController+*` entry points | `msg-ui` | `site-comments` (page sheet row), `msg-push` (Send in Plain activity, notification tap routing) and `msg-safety` (menu items) give the lead one hunk each, applied after `msg-ui` merges |
| `ControlRules.swift` | `msg-ui` (Messages chip, Send row) | `site-comments` puts `ControlRules.siteComments` in a new file as an extension |
| `BrowserCore/FixedChoices.swift` | Shared hotspot | Each lane adds values in its own `FixedChoices+<Lane>.swift` extension; edits to the shared file only by `intro-glyph-fix` (already in flight) |
| `PerfSignposts` | Shared | Each lane adds `PerfSignposts+<Lane>.swift` |
| `docs/decisions.md`, `docs/state-rules.md`, `docs/ui-reference.md` | Shared hotspot | Each lane appends its own dated section at the end; never edits another's. Lead resolves end-of-file conflicts by keeping both |
| `SettingsView.swift` | `intro-glyph-fix` first | `msg-safety` rebases its hunk on it (see §6 on "Settings > Messages") |
| `server/internal/app/app.go` routes, migrations | Lead resolves | `msg-safety` and `site-comments` each add route lines only. Migration numbers: `site-comments` `0011`, `msg-safety` `0012`; next free after that |
| Messages UI tests switch `-PlainTestMessages` (scripted server, isolated Keychain group) | `msg-core` provides the scripted server | UI lanes add scenarios in their own test files |

## 3. Merge order (into `messages`)

Run `xcodegen generate` after every merge. Each lane passes its own gates first
(`docs/workflow.md`).

| Step | Merge | Hotspots to expect |
|---|---|---|
| 1 | `intro-glyph-fix`, then `intro-live-music` | `FixedChoices.swift`, `SettingsView.swift`, `docs/research/intro-sound.md` |
| 2 | `msg-safety` server part and `site-comments` server part (any order; Go only) | `app.go` route lines, migrations `0011`/`0012`, `docs/messages-*.md` sections |
| 3 | `msg-core` | `Package.swift`, `docs/decisions.md` |
| 4 | `msg-passport`, then the lead's entitlement keys (§2, entitlements row) | `project.yml`, `Plain/Plain*.entitlements`, `Plain/Info.plist` (API host, RP id) |
| 5 | `msg-ui` | `PageSheet.swift`, `ControlRules.swift`, `BrowserViewController+*`, `WebEngine` (embeds out of DEBUG) |
| 6 | `msg-update-intro` | `FeatureUI/Intro/*` (after step 1), launch rules |
| 7 | `msg-push` | `project.yml` (two targets), `scripts/lib/check-isolation.zsh`, app delegate, then its shell hunks |
| 8 | `msg-safety` app part | `SettingsView.swift`, its hunks in `msg-ui` menus and `msg-passport` requests |
| 9 | `site-comments` app part, then its page sheet hunk | `PageSheet.swift`, `ControlRules` |

Push `messages` after steps 2, 3, 5, 7 and 9, so the dev server and the next lane's base stay
current.

## 4. Integrated test batch after each wave

All jobs through `~/.claude/scripts/plain-remote.zsh`; perf A/B pinned to one host.

| After | Suites | Matrix (`scripts/matrix.sh --quick --rows …`) | Device (lead, if the Duo is offered; else listed for the device pass) |
|---|---|---|---|
| Step 1 | `swift test --filter 'Soundtrack|Intro'`; `IntroTests` | `17,duo-outer,duo-inner` on the intro | Intro with music on the Duo |
| Step 2 | `server/scripts/test.sh` (`go test -race ./...`) | — | — (dev deploy, §5) |
| Steps 3–4 | `swift test --filter 'MessagesCore|Messages|Storage|PlainSQLite'`; UI: sign-up flow with `-PlainTestMessages` | Passport screens: `se,17,max,duo-outer,duo-inner,ipad-mini` + `se-ax3,17-dark` | Release build signs with SIWA and associated domains; Sign in with Apple and passkey against dev (plan §14 "Passkeys") |
| Steps 5–6 | All Messages unit suites; UI: list, conversation, send, card, post frame and Back, update intro; `scripts/perf-ab.sh origin/dev` (launch, link paint and memory must not move; `messagesOpenMs`, `conversationOpenMs`, `sendMs`, `postOpenMs` reported) | Page sheet signed in and out, list, conversation, post frame: `se,17,max,duo-outer,duo-inner,ipad-mini,ipad-pro-land` + `mini,se-ax3,17-xxxl,ipad-pro-third,17-dark,17-motion` | Card-to-tab zoom; Instagram and YouTube from a real chat; update intro proofs (`messages-update-intro.md` §8) |
| Steps 7–9 | Everything above; `MessagesNotify`, handoff, safety and Site Comments suites; isolation check; full UI suite once | Share sheet, report sheet, Blocked list, Site Comments states: `se,17,duo-outer,duo-inner` + `se-ax3,17-dark` | NSE (locked phone, avatar, "New message" fallback), notification proofs P1, P2, P5, P13, Share extension send-once and 60 MB memory, report reaches the owner |
| Before the owner's install | Full UI suite, `matrix.sh --quick` on every Messages row, perf A/B, Release Plain Dev build | — | The morning walk: fresh install, intro with music, Messages step, sign-up, handle, Passport print, add a friend, DM text and card, post frame and Back, reply, react, edit, unsend, group, background push and inline reply, share from Safari, Site Comments, report and block |

A step that fails its batch stays off behind its `FixedChoices` ship flag; the build goes ahead
and the morning note names it.

## 5. Dev server deploys

The Railway project `plainbrowser-dev`, service `plain-server`, environment `dev`, deploys
**from GitHub branch `messages`, root `/server`, on changes under `/server/**`** (Railpack, `go
build -o plain-server ./cmd/plain-server`, healthcheck `/healthz`, domains
`api.dev.plainbrowser.com` and `dev.plainbrowser.com`). So:

1. Merge the server change into `messages` (it passed `server/scripts/test.sh`), then
   `git push origin messages`. A push with no `/server` change does not redeploy.
2. Watch the deploy (Railway dashboard or MCP `list-deployments`); migrations run at start.
3. Check `curl https://api.dev.plainbrowser.com/healthz` → `ok`, `/readyz` → `{"status":"ok"}`,
   and `https://dev.plainbrowser.com/.well-known/apple-app-site-association` lists the app and
   share ids.
4. A failed deploy: Railway keeps the last good one serving; fix forward on `messages`.
5. Variables: list **names only** (MCP `get-service-config` shows names without values). Set
   today: Apple (team, key, audiences), APNs key and key id (topic defaults to the first Apple
   audience, Plain Dev's id), bucket, passkey RP id, rate and tombstone keys, `PLAIN_ENV`. Not set:
   `PLAIN_AASA_APPS` (derived from the team id) and `PLAIN_APNS_TOPIC` (derived).

## 6. Phase 1 items no lane covers

| Item | Proposal |
|---|---|
| **A second person to chat with** for the morning review (one phone) | Dev-only `plain-server testers mint --handle <h>` (refused unless `PLAIN_ENV=dev`) and a macOS CLI `tools/plain-friends` on `msg-core`'s engine: three friends that accept, reply, react, edit, unsend, send cards and join a group. Without it the review stops at sign-up and empty states. Needs one small lane after step 3 |
| The owner's invite code (the gate is on) | Lead: `plain-server invite mint` on dev; give it to the owner, never commit it |
| **Onboarding's Messages step** (`IntroModel.Step.messages`, placement §7), which the update intro reuses | Confirm `msg-update-intro` builds it; else it is unowned |
| "Send in Plain" in the in-app share sheet; `plainbrowser://add`, `/join#`, `/@handle` recognized when loaded | Confirm `msg-push` (activity) and `msg-passport` (links); else unowned |
| Messages rows in `docs/state-rules.md` and the signpost inventory (plan §8) | Lead, from the lanes' appended sections, after step 9 |
| New budgets `messagesOpenMs`, `conversationOpenMs`, `sendMs`, `postOpenMs` in `perf/budgets.json` | Lead, after step 5 |
| Privacy text (`docs/privacy.md`, plan §3.1) and `PrivacyInfo.xcprivacy` | Lead; not needed for the morning, needed before TestFlight |
| **"Settings > Messages"** in `msg-safety` | Conflicts with placement §10 ("No Messages switch in Settings") and §6.2 of share-profile (Blocked lives in the Passport). Lead to confirm the owner asked for it; else move the Blocked list and read receipts into the Passport |
| Lobby music | Waits for steps 1 and the owner's three answers (`lobby-music.md` §10); wave 3 |
| Rich previews (players) | Gated on the lawyer's read; not in the alpha. The video glyph and length on a card are `msg-ui`'s |
| Notification-filtering entitlement | Apple request (owner); without it clear and unsend pushes stay off, by design |

## 7. Risks to the morning build

| Risk | Fallback |
|---|---|
| Plain Dev's capabilities (SIWA, associated domains, communication notifications, keychain group, two new extension App IDs) fail to provision | Build Release once right after step 4 to find out. SIWA fails: passkey only. An extension fails: build without its target and ship the app alone |
| Push on dev (APNs key, sandbox token) | Live delivery over the event stream while Plain is open; push listed as pending |
| Ten merges in one night; `msg-core`'s API moving | Adapters in consumer modules; this order; anything red at 06:00 ships off behind its flag |
| Passkeys and Apple's AASA cache | `?mode=developer` with Developer Mode on; else Sign in with Apple |
| No second account | `tools/plain-friends` (§6) |

## 8. Owner

1. Confirm "Settings > Messages" (§6), or let it move into the Passport.
2. Lobby music's three decisions, or "take the recommendations".
3. Morning: the phone unlocked on the build Mac's network, Developer Mode on; sign in to the
   developer account in Xcode on the build Mac if a capability needs it.
