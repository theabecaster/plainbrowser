# Private abuse tuning (design)

Owner, 2026-12-09: the server code stays public, so anyone can check the end-to-end encryption
claim. The abuse-tuning parts move private, and nothing may break. Accepted direction: the word
list and thresholds become private configuration on Railway; the review bot and the
review-account scripts move to a private repository.

Evidence is against `origin/dev` 0e2eb38b. Status: design only. No code yet.

## 1. Inventory: what moves, what stays

Rule: a value moves only when hiding it costs an abuser something. A value the server shows in
its own answers gains nothing from hiding.

| Item | Where | Moves? | Why |
|---|---|---|---|
| Blocked-word list: 249 entries (2,496 bytes), embedded with `go:embed` | `server/internal/comments/blocked-words.txt`; `service.go:72` | **Yes** | The whole list in one file lets a spammer avoid every entry at once. Without it he must probe word by word, against the posting limits, with an account that can be banned |
| Blocked-host list: 12 URL shorteners, embedded | `comments/blocked-hosts.txt`; `service.go:75` | **Mechanism only** (optional variable) | Today's entries are generic. Later entries (spam domains) are tuning. The same loader covers both, so the cost is small |
| Matching rules: NFKD, lowercase, accents dropped, whole words, plurals, joined letters | `comments/wordfilter.go:11-172` | Stays | It is code. The rules are generic and a spammer learns them from refusals. Tests need them |
| Automatic hold or hide threshold, reporter eligibility, reporter weight | none | Nothing to move | **They do not exist.** "A report never hides anything by itself" (`comments/write.go:481`). The owner holds by hand (`comments/owner.go:69`). The only reporter rule is one report per comment per reporter (`write.go:532`) |
| Rate limits per route: about 45 rules | `auth/limits.go:16-32`, `auth/email.go:52-59`, `auth/profile.go:27-28`, `auth/review.go:43`, `comments/write.go:203-217,421,556`, `comments/service.go:43-48`, `devices/bundles.go:27-29`, `devices/delivery.go:217-241`, `devices/requests.go:146-150`, `devices/handlers.go:27`, `devices/history_log.go:58-61`, `nearby/nearby.go:47-53`, `aireports/aireports.go:44-45`, `web/web.go:425` | Stay | Each refusal is a 429 with `Retry-After` set to the window's end (`httpx/errors.go:58`), so a client reads the window and counts to the limit. Hiding them buys nothing |
| Comment rules: 500 characters, 2 links, no links for 7 days, same text within 24 hours, new-account tiers | `comments/service.go:29-48`, `write.go:110` | Stay | The error text states each one ("no links in an account's first 7 days"), and the app shows them |
| Sign-up and invite limits: 5 accounts a day per address, 50 a day in all, 200 accounts, invite rules | `auth/limits.go:21-25`, `devices/invites.go:18-21`, migration `0002_auth.sql:17` | Stay | Shown by `signups_paused`, `invite_limit` and the public `/readyz` codes |
| Silent values: DM requests dropped after 3 deletes; 10 request pushes a day; pings past 3 a minute lose their sound | `devices/requests.go:25`, `devices/request_push.go:27`, `devices/bundles.go:29` | Stay | They protect the receiver. A sender who knows the number gains nothing: he cannot see the drop either way and needs a new account in both cases. They are part of the protocol's documented behaviour |
| Owner alert caps: report push every 10 minutes, reminder after 20 hours, 80 % and 90 % health codes | `devices/reports.go:34-35`, `auth/create.go:159`, `auth/email.go:158`, `auth/invites.go:305` | Stay | They page the owner. They refuse nobody |
| Budgets with a variable already | `config/config.go:114-128` | Stay | Cost caps, not abuse tuning |
| Review sign-in on the server: fixed code path, `review setup\|status\|unlock`, 10 wrong codes a day | `auth/review.go`, `ops/review.go`, `config/config.go:437-502` | Stays | It is a sign-in path. Users must be able to audit it. The codes and addresses were never in the repository (Keychain and Railway) |
| Review bot: review mode of the test friends | `tools/plain-friends/review.go`, `review_e2e_test.go`, 8 branches in `brain.go`, `receive.go`, `identity.go`, `stream.go`, `main.go`, the `team` voice in `talk.go:61` | **Yes** (owner's decision) | It holds no secret. What it hides is small: how App Review's contact behaves |
| Review scripts | `scripts/review-account.sh`, `scripts/review-bot-status.sh`, the `--review` branch of `tools/plain-friends/launchagent.sh` | **Yes** | Operator tooling: Keychain item names, the Railway service, the rotation steps |
| Operator runbook | `docs/app-review-guide.md:166-338` ("The review accounts", "Steps for the lead", "Keeping Plain Team up", "Testing the review accounts") | **Yes** | It states production's live state (account count, no moderator yet, where the bot runs) and the lockout procedure |
| Test friends | the rest of `tools/plain-friends`, `plain-server testers`, `TestE2E` | Stay | Dev and tests need them. They run on the dev server only |

Restatements of the list: `comments/NOTICE.txt`, `wordfilter_test.go:10-75` (pins 249; runs every
entry and 13 innocent sentences against the real list), `docs/app-review-guide.md:101`,
`docs/app-store-submission.md:98-102,540-541`, `docs/research/site-comments.md:468-477`,
`docs/decisions.md:10386-10420`. The limits are restated in about 12 documents and in the app
(`FixedChoices+SiteComments.swift`, `MessagesRules.swift`). They stay, so none of that changes.

**Result: one thing moves to Railway, the word list. No threshold moves, because the one that
would matter (an automatic hold) does not exist.** Rule from now on: a new automatic action
(auto-hold, auto-restrict, reporter weight) is added as a private variable with a public default.

## 2. Mechanism

Two variables, read by `config.Load`. That is the first step of a start and of
`plain-server check-config`, before the database is opened.

| Variable | Value | Unset |
|---|---|---|
| `PLAIN_BLOCKED_WORDS` | base64 of the gzip of the list (UTF-8, one entry a line, `#` comments), or the word `builtin` | dev: the built-in list. **prod: refuses to start** |
| `PLAIN_BLOCKED_HOSTS` | the same form, one host a line | the built-in shorteners, in every environment |

- **Size.** Today's list is 1,673 characters encoded. Railway's documentation states no
  per-variable limit; multi-line variables and `.p8` keys of similar size already work. Linux
  allows 128 KiB for one variable. The loader refuses more than 64 KiB encoded, 256 KiB
  decoded, 10,000 entries, or an entry over 100 bytes.
- **Why encoded.** One entry has an accent, and a pasted multi-line value can lose line breaks
  (the `.p8` incident of 12-06). The gzip checksum catches a cut paste. The dashboard does not
  show the words at a glance.
- **Malformed** (not base64, not gzip, bad checksum, not UTF-8, no entry, an entry with no letter
  or digit, over a limit): `config.Load` fails in every environment. The message names the
  variable and the reason, never the value. On Railway the new deployment stops before the
  migrations and the old build keeps serving (`docs/messages-prod-deploy.md` §9, "What a deploy
  does"). It never falls back.
- **Unset in prod: refuse.** This follows `requireProd` (`config.go:413`): a missing setting must
  not start a service that looks healthy with a weaker feature. After step (c) below the
  built-in list is small, so a silent fallback would be a real loss. Refusing costs no downtime:
  the deploy fails before migrating and the old build serves on. The one way to an outage is to
  delete the variable with `--skip-deploys` and then have the container restart. The same is
  true of every required variable today. A self-hoster who wants the generic list sets
  `PLAIN_BLOCKED_WORDS=builtin`: a stated choice, never a silent one.
  Rejected: start on the built-in list and turn `/readyz` red. It keeps the service up in that
  one case, but the filter would be weak until someone reads the alert.
- **Built-in list** (stays in the public repository after step c): about 25 entries, the
  unambiguous strong profanity and slurs, English and Spanish, a subset of today's file. So
  `NOTICE.txt` (CC-BY-4.0) stays true, and dev, tests, CI and a self-hoster have a working
  filter. The lead picks the entries.
- **What says which list runs.** The start log, one line:
  `word list: source=env entries=249 sha256=<first 12 hex>` (`source` is `env`, `builtin` or
  `default`), and the same for hosts. `plain-server check-config` prints the same two lines after
  `config ok`. The hash covers the entries joined by line feeds. Never a word. Not on `/readyz`:
  it is public, and a hash there would let anyone confirm a guessed list.
- **Operator tool, in the public server:** `plain-server words encode < list.txt` prints the
  variable's value on stdout and the count and hash on stderr. It refuses a list that fails the
  loader's checks or the lint: an entry that repeats once folded, or the list refusing one of
  the 13 innocent sentences (today's `TestBlockedWordsPassInnocentText`, moved into the command).
  No database. It prints no word: a failure names the entry's line number.
- **Wiring.** `config.Config` gains `BlockedWords`, `BlockedHosts` and their sources.
  `app.go:486` passes them to `comments.New`. Nothing reloads at run time: a new list is a
  variable change and a deploy, which Railway does without downtime.
- **Tests.** `wordfilter_test.go` already uses made-up tokens for the matching rules. The tests
  that read the real file run against the built-in list, with no pinned count. New config tests
  use made-up lists: each malformed case; unset in dev and in prod; `builtin`; errors and logs
  hold no entry. A flow test posts a made-up word from a variable-supplied list and expects
  `blocked_text`.
- **The private list's home:** the operator repository (section 4), as `tuning/blocked-words.txt`,
  with a script that pipes `words encode` into `railway variable set --stdin`.

## 3. Rollout

The lead runs every production step. Each step leaves production working if the next never
happens.

| Step | Action | Proof | Back out |
|---|---|---|---|
| a | Set `PLAIN_BLOCKED_WORDS` on production to **today's list**: `words encode < server/internal/comments/blocked-words.txt`, piped to `railway variable set --stdin --skip-deploys`. The running build ignores it | `railway run … check-config` from the new branch prints `source=env entries=249` and the hash that `words encode` printed | Delete the variable |
| b | Promote the build that reads the variable. It still embeds the full list, and prod requires the variable | The start log line: `source=env entries=249`, the same hash. The lead posts one listed word on production (refused, `blocked_text`) and one clean comment (accepted) | A deploy that fails at config: fix the variable, redeploy. The old build never stopped. After a good deploy: fix forward (§9). This change adds no migration |
| c | Only after b is proven: a commit swaps the embedded file for the small built-in list and updates the tests and documents. Promote it | The same log line, unchanged: production never read the embedded file | Revert the commit |
| d | Change the private list (below) | A new hash in the log; one new entry refused live | Set the old value again |

**Stated plainly:** git history and every existing fork keep today's 249 entries forever. Step c
hides nothing that is already out. The value is in what changes after it. So step d matters:
soon after c, extend the private list (entries the public file never had: current spam phrases,
variants seen in reports), and keep adding from reports. Rewriting history is not worth it: it
would break every clone and lane, and the forks keep the list anyway.

## 4. Review bot and review tooling: a private repository

**One new private repository, `plain-ops`**, apart from `plain-mod`. `plain-mod` is a Rust app
with its own release and install line; scripts, a Go overlay and runbooks do not belong in that
release. `plain-ops` holds:

- `review/`: `review.go`, `review_e2e_test.go`, the review flag and the `team` voice (the overlay
  below);
- `scripts/`: `review-account.sh`, `review-bot-status.sh`, `launchagent.sh` (review only; the
  same label `com.plainbrowser.plain-review-friend`, binary path, log and state as today),
  `build-bot.sh`, `test.sh`, `set-words.sh`;
- `docs/`: the four runbook sections of `app-review-guide.md`;
- `tuning/blocked-words.txt`: the private list.

No GitHub Actions. `scripts/test.sh` runs the bot's tests on a test Mac. License: the owner's own
code, unpublished, as `plain-mod`.

**The split of `tools/plain-friends`.** The engine (protocol client, stream, state) must stay
public: `TestE2E` and the dev friends use it. Review mode is about 400 lines on top. Three ways:

1. **Overlay (recommended).** Public `plain-friends` replaces its `cfg.Review != nil` branches
   with a small set of unexported hooks, nil for the test friends: sign-in, "answer only this
   account", "never accept requests", a tick, plain answers only. `plain-ops/review/*.go` are
   `package main` files that set the hooks and add the `-review` flag in `init`.
   `build-bot.sh` exports `tools/plain-friends` from the public repository at a pinned commit
   (`git archive`, the commit in `PUBLIC_SHA`), copies the overlay files in, and runs
   `go vet`, `go test` and `go build`. One source for the protocol; a bot fix made in public
   arrives by moving `PUBLIC_SHA`; nothing in public names App Review.
2. **A copy.** `plain-ops` holds a full copy of the tool. Simplest today, but the `messages` lane
   changes the protocol often, and every fix would be made twice.
3. **A library.** The engine becomes an importable package with exported hooks. Standard Go, but
   it renames the public package, moves its command, and exports about 15 methods for one user.

The bot's state file keeps the fields `Welcomed` and `CommentsSeeded` under the same JSON names
in the public `State` (as a generic `Extra` would lose them), so a rebuilt bot does not greet or
seed twice.

**What stays public and why.** `auth/review.go`, `ops/review.go` and the `PLAIN_REVIEW_*`
settings: they are a sign-in path in the server, and the claim "check the code" must cover it.
The handles `@plain.review` and `@plain.team` are visible in the app. The App Review checklist
of `app-review-guide.md` (guidelines, risks, gaps, sources) stays; it gets a short paragraph on
how the review sign-in works on the server and one line saying the operator runbook is kept
privately. Sensitive, and moving: production's state, where the bot runs, the Keychain item
names, the rotation and lockout steps.

**The running bot keeps working.** The binary on test Mac 2 is installed in `~/.local/bin` and
its LaunchAgent names only that path. Moving source touches neither. **Do not reinstall it
while the app is in App Review.** `plain-ops/docs` carries the new commands: install
(`scripts/build-bot.sh`, then `scripts/launchagent.sh install`), and rollback (the install keeps
the replaced binary as `plain-review-friend.prev`; `launchagent.sh rollback` puts it back; the
last public commit with review mode is recorded in the README, to rebuild from it).

**Order.** P1, public: the hooks, with review mode still in the tree and using them; tests pass
unchanged. Then `plain-ops` is prepared from P1 and its `test.sh` passes, including
`TestReviewE2E` against a local server. Only then P2, public: remove `review.go`, its test, the
scripts, the `--review` branch and the runbook sections, and fix every reference:
`docs/app-store-submission.md:231-232,510,536-538,583-584`, `docs/messages-prod-deploy.md:70`,
`server/.env.example:80-81`, `server/internal/ops/review.go:13,28,238`,
`tools/plain-friends/fatal.go:92`, `main.go:147,154`, `stream.go:552,560`, `identity.go:20`.
Old entries of `docs/decisions.md` stay as written; a new entry records the move.

## 5. What breaks if this is done wrong, and the test for each

| Failure | Test |
|---|---|
| The filter fails open: an empty or unparsed list starts | Config tests: every malformed value is an error; a list with no entry is an error. `comments.New` with an empty filter in prod is a start error |
| The deploy refuses to start | The order a, then b. `check-config` against production's variables before the promote (deploy checklist step 5, required for this promotion). A config failure stops before migrating; the old build serves |
| Production silently runs the small list | prod requires the variable; the start log names the source; step b's live refusal |
| A word leaks into a log, an error or the CLI | Tests capture the log and every error for made-up entries and assert none appears |
| The test friends lose a dependency | Public `tools/plain-friends`: `go vet ./... && go test ./...` after P1 and after P2; `TestE2E` against `with-local-server.sh`; `plain-server testers` flow tests |
| The review bot stops building | `plain-ops/scripts/test.sh` at the pinned commit: build, unit tests, `TestReviewE2E` |
| The bot greets or seeds twice after a rebuild | A state test: a state file written by today's binary loads with `Welcomed` and `CommentsSeeded` set |
| Documents or scripts point at moved files | After P2: `git grep -nE 'review-account|review-bot-status|launchagent.sh --review|plain-friends -review|blocked-words.txt'` over `scripts/`, `docs/`, `.github/`, `server/`, `tools/` shows only `docs/decisions.md` history and this file. `.github/` has no reference today; `scripts/testflight.sh` and the release scripts have none; `build/lane-rules.md` has none |
| CI | `ci.yml`'s server job runs `go vet` and `server/scripts/test.sh`: it must pass with no variable set (dev, built-in list) |

## 6. Privacy policy and terms

No sentence changes. `terms.md:38` says "Plain refuses comments with words and links it does
not allow, and limits how fast anyone can post": true before and after, with no number and no
list. `privacy.md` does not mention the list, the bot or the review accounts.

## 7. Decisions for the lead and the owner

1. **No threshold moves** (recommended): none exists that hiding would protect. Confirm, or
   name a value to move anyway.
2. **prod requires `PLAIN_BLOCKED_WORDS`** (recommended), against "start on the built-in list
   and alert".
3. **`PLAIN_BLOCKED_HOSTS`** as an optional variable now (recommended), or later.
4. **The built-in list's entries** (about 25): the lead picks.
5. **`plain-ops`** as a new private repository (recommended), against reusing `plain-mod`.
6. **Overlay** for the bot (recommended), against a copy or a library.
7. **Extend the private list soon after step c** (recommended): without it the move protects
   nothing.
