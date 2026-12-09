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
| Blocked-word list: 249 entries (2,496 bytes), embedded with `go:embed` | `server/internal/comments/blocked-words.txt`; `service.go:72` | **Yes** | The whole list in one file lets a spammer avoid every entry at once. Without it he must probe word by word. Today probing is free (the check runs before the posting limits), so section 2 adds a limit on refusals |
| Blocked-host list: 12 URL shorteners, embedded | `comments/blocked-hosts.txt`; `service.go:75` | Stays for now | Today's entries are generic. A private host list needs its own validation; deferred until there are spam domains to list |
| Matching rules: NFKD, lowercase, accents dropped, whole words, plurals, joined letters | `comments/wordfilter.go:11-172` | Stays | It is code. The rules are generic and a spammer learns them from refusals. Tests need them |
| Automatic hold or hide threshold, reporter eligibility, reporter weight | none | Nothing to move | **They do not exist.** "A report never hides anything by itself" (`comments/write.go:481`). The owner holds by hand (`comments/owner.go:69`). The only reporter rule is one report per comment per reporter (`write.go:532`) |
| Rate limits per route: about 45 rules | `auth/limits.go:16-32`, `auth/email.go:52-59`, `auth/profile.go:27-28`, `auth/review.go:43`, `comments/write.go:203-217,421,556`, `comments/service.go:43-48`, `devices/bundles.go:27-29`, `devices/delivery.go:217-241`, `devices/requests.go:146-150`, `devices/handlers.go:27`, `devices/history_log.go:58-61`, `nearby/nearby.go:47-53`, `aireports/aireports.go:44-45`, `web/web.go:425` | Stay | Each refusal is a 429 with `Retry-After` set to the window's end (`httpx/errors.go:58`), so a client reads the window and counts to the limit. Hiding them buys nothing |
| Comment rules: 500 characters, 2 links, no links for 7 days, same text within 24 hours, new-account tiers | `comments/service.go:29-48`, `write.go:110` | Stay | The error text states each one ("no links in an account's first 7 days"), and the app shows them |
| Sign-up and invite limits: 5 accounts a day per address, 50 a day in all, 200 accounts, invite rules | `auth/limits.go:21-25`, `devices/invites.go:18-21`, migration `0002_auth.sql:17` | Stay | Shown by `signups_paused`, `invite_limit` and the public `/readyz` codes |
| Silent values: DM requests dropped after 3 deletes; 10 request pushes a day; pings past 3 a minute lose their sound | `devices/requests.go:25`, `devices/request_push.go:27`, `devices/bundles.go:29` | Stay | Documented protocol rules that protect the receiver. Knowing them helps a sender a little (pacing under a cap); too little to justify private configuration |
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

**Result: one thing moves to Railway, the word list, and one limit is added (refusals). No threshold moves, because the one that
would matter (an automatic hold) does not exist.** Rule from now on: a new automatic action
(auto-hold, auto-restrict, reporter weight) is added as a private variable with a public default.

## 2. Mechanism

One variable, `PLAIN_BLOCKED_WORDS`, read by `config.Load`: the first step of a start and of
`plain-server check-config`, before the database is opened or migrated.

| Value | Meaning |
|---|---|
| base64 of the gzip of the list (UTF-8, one entry a line, `#` comments) | this list **replaces** the built-in one |
| `builtin` | the built-in list, as a stated choice (a self-hoster) |
| unset | dev: the built-in list. **prod: refuses to start**, and the error names `builtin` |

`PLAIN_BLOCKED_HOSTS` is **deferred** (both reviewers): hosts need their own rules (bare host,
no scheme, path or port; replace or merge), and today's 12 shorteners are generic.

- **A leaf package, `internal/wordlist`** (no database, no HTTP): the embedded file, the folding
  (`splitWords`, `filterWords`, moved from `comments`), the filter, the parser, the validation and
  the hash. `config.Load` and `comments` both use it, so validation uses the matcher's own
  folding and still runs before any database work.
- **Parsing.** Trim white space around the value (a paste or `--stdin` adds a line feed). Accept
  the base64 forms `config.decodeBase64` accepts. Read at most 256 KiB + 1 byte from the gzip
  reader: more is refused (no decompression bomb), and the read must reach the reader's own end
  of stream without an error, which is where Go checks the checksum and length; a cut value
  never yields an accepted prefix. A leading byte-order mark is dropped, not an error. Limits: 64 KiB
  encoded, 256 KiB decoded, 10,000 entries, 100 bytes an entry.
- **Malformed is refused in every environment**, before migrations: not base64, not gzip, bad
  checksum, over a limit, not UTF-8, no entry, or **any entry that folds to nothing**
  (`len(filterWords(e)) == 0`; a Hangul filler is a letter and still folds to nothing). The error
  names the variable and the reason, and for an entry its line number. Never the value. On
  Railway the new deployment stops and the old one keeps serving. It never falls back.
- **Unset in prod: refuse.** As `requireProd` (`config.go:413`): a missing setting must not start
  a service that looks healthy with a weaker feature. A normal promotion costs no downtime: the
  deploy fails before migrating and the old deployment serves on. It is not free in one case: a
  container that restarts after the variable was deleted with `--skip-deploys` cannot start, as
  with every required variable today. The runbook says how to restore the last value (below).
  Rejected: start on the built-in list and turn `/readyz` red; the filter would be weak until
  someone reads the alert.
- **No fallback after `Load`.** `Config.BlockedWords` is always filled by `Load`. `comments.New`
  takes the list as an argument and embeds nothing; an empty list is a start error, raised in
  `app.Start` before the database is opened. Test fixtures that build a `Config` by hand
  (`flowtest`) set `BlockedWords` themselves.
- **What says which list runs.** `comments.New` logs one line from the list it compiled:
  `word list: source=env entries=250 sha256=<first 12 hex>` (`env`, `builtin`, or `default` for
  unset in dev). `check-config` prints the same line after `config ok`. The hash covers the
  entries joined by line feeds. Never a word. Not on `/readyz`: it is public.
- **Operator command: `plain-server words encode < list.txt`.** Dispatched in `run()` before
  `command()`, so it reads no configuration and opens no database. It prints the value on stdout
  and the count and hash on stderr. It refuses a list that fails the loader or the lint (two
  entries equal once folded; one of the 13 innocent sentences refused). A failure names a line
  number, never a word. The 13 sentences live in `wordlist`, shared with the unit test, which
  still runs them against the built-in list.
- **Probing costs something (new, small).** Today the word check runs before every posting limit
  (`comments/write.go:179`, limits from `:203`), so a refused post costs nothing and anyone can
  test a dictionary at full speed. A private list is worth little while that holds. So: each
  `blocked_text` refusal counts in `comment_blocked`, per account, committed outside the post's
  transaction and after it has rolled back, so no second connection is held (as `auth`'s failure
  counters). Past 10 in a day, posting answers the usual 429 until the next day. The count is
  checked before the word check and is the only place it is checked (`blockedWord` has one
  caller, `write.go:179`). A retry of a comment that was already stored still answers that
  comment, as today (the retry check comes first). The number stays public: a 429 shows it. A person rarely trips the filter
  10 times a day; the app already handles this 429.
- **Built-in list** (public, after step c): about 25 entries, a subset of today's file, so
  `NOTICE.txt` (it moves to `wordlist` beside the file) stays true and dev, tests, CI and a self-hoster have a working filter.
- **Documents:** `docs/messages-prod-deploy.md` §2 and `server/.env.example` gain the variable and
  `builtin`.
- **The private list's home:** the operator repository (section 4), `tuning/blocked-words.txt`.
  Its history is the record of every value, and the file `tuning/DEPLOYED` records the commit and
  hash of the list production last started with. `scripts/set-words.sh`:
  1. checks that the directory is linked to the production project (`railway status`), and stops
     if not;
  2. encodes with `go run ./cmd/plain-server words encode` in `$PLAIN_REPO/server` (default
     `~/plainbrowser`; a worktree can be named) into a shell variable, and stops on any error or
     an empty result. A pipe from the encoder straight into Railway is never used: a failed
     encoder would set an empty value;
  3. runs `railway variable set PLAIN_BLOCKED_WORDS --stdin --skip-deploys -s plain-server
     -e production`, and prints that **no deploy was started**.
  The value is read only at a start. So every change after step a is: `set-words.sh`, then
  redeploy the current `server-prod` build (`railway redeploy`), then check `/readyz`, the log's
  hash and one live refusal, then update `DEPLOYED`. Back out: check out the commit in
  `DEPLOYED`'s previous entry, and the same three steps. A container that cannot start because
  the variable is gone: the same, from `DEPLOYED`.

## 3. Rollout

The lead runs every production step. Each step leaves production working if the next never
happens.

| Step | Action | Proof | Back out |
|---|---|---|---|
| 0 | `git diff origin/server-prod origin/dev -- server/internal/comments/blocked-words.txt` is empty. Commit that file to `plain-ops/tuning/`, **plus one canary entry**: a made-up token no list holds | Count 250. A private check: the decoded value equals the 249 plus the canary, and every entry is refused in the three forms of today's `TestBlockedWordsRefuseEveryEntry` (the lint of `words encode` runs the innocent sentences) | — |
| a | `set-words.sh` sets the variable on production, without a deploy. The running build ignores it | `railway run -e production -s plain-server -- go run ./cmd/plain-server check-config` from the new branch: `source=env entries=250` and the hash `words encode` printed | Delete the variable, with `--skip-deploys` |
| b | Promote the build that reads the variable. It still embeds the full 249 | The start log: `source=env entries=250`, the same hash. Live, by the lead: the **canary** is refused (`blocked_text`): only the variable holds it, so this proves the variable is enforced. One listed word is refused. One clean comment is accepted, then deleted | A deploy that fails at config: fix the variable, redeploy; the old deployment never stopped. After a good deploy: fix forward (`docs/messages-prod-deploy.md` §9). This change adds no migration |
| c | After b is proven: a commit swaps the embedded file for the small built-in list. Promote | The same log line. Live: the canary and one word that is in the private list and **not** in the built-in list are both refused | Revert the commit |
| d | Change the private list: remove the canary, add entries (below). `set-words.sh`, **then redeploy** | A new hash in the start log; one new entry refused live | The last good commit of the list (`DEPLOYED`), `set-words.sh`, redeploy |

**Stated plainly:** git history and every fork keep today's 249 entries forever. Step c hides
nothing that is already out; it only stops the tip from carrying the list. The value is in what
changes afterwards, so step d matters: soon after, add entries the public file never had
(spam phrases, variants seen in reports), and keep adding from reports. Rewriting history is not
worth it: it breaks every clone and lane, and the forks keep the list anyway.

## 4. Review bot and review tooling: a private repository

**One new private repository, `plain-ops`**, apart from `plain-mod` (a Rust app with its own
release and install line). It holds:

- `review/`: the review-mode Go files and their tests (the overlay below);
- `scripts/`: `review-account.sh`, `review-bot-status.sh`, `launchagent.sh`, `build-bot.sh`,
  `test.sh`, `set-words.sh`;
- `docs/`: the operator runbook;
- `tuning/blocked-words.txt`.

No GitHub Actions; `scripts/test.sh` runs on a test Mac. License: the owner's own code,
unpublished, as `plain-mod`.

**The split of `tools/plain-friends`.** The engine (protocol client, stream, state) stays
public: `TestE2E` and the dev friends use it. Review mode is about 400 lines on top. Options:
a full **copy** in `plain-ops` (every protocol fix made twice; the `messages` lane changes it
often); a **library** (renames the public package, moves its command, exports about 15 methods
for one user); or an **overlay**, recommended:

- Public `plain-friends` gets a `Hooks` struct on `Config` (zero for the test friends) in place
  of every `cfg.Review != nil` branch: sign-in; "is this sender answered"; "accept requests";
  "plain answers only" (`brain.go:68,102,113,178`, `receive.go:62`); a tick (`stream.go:168`).
  `Friend` gets one `mode any` field for a mode's own state, per friend, never a global. `main.go`
  gets two registration lists: extra flags, and a step after `flag.Parse` that may set the
  server, state directory, names and hooks and lift the production guard (`main.go:99-110`).
  `talk.go`'s voices become a map a mode can add to.
- `plain-ops/review/*.go` are `package main` files. Their `init` only registers the `-review`
  flag and the after-parse step. Hooks are set on that run's `Config`, so tests stay isolated.
- `State` keeps `Welcomed` and `CommentsSeeded` under the same JSON names, so a rebuilt bot does
  not greet or seed twice.
- **A public test keeps the hooks alive:** it drives every hook with fakes and round-trips a
  state file with both fields. Without it a public refactor could break the private build
  unseen.
- `build-bot.sh` and `test.sh` export, at the commit in `PUBLIC_SHA` and with the same layout,
  `tools/plain-friends`, `docs/messages-fixtures` (`proto/conformance_test.go:22` reads it) and
  `server/` (for the local server), copy the overlay in, and run `go vet ./...`,
  `go test ./...` and `go build`.
- **Private tests:** the flag sets the production server, the state directory and the one
  friend, and an explicit `-server` wins; `TestReviewE2E` against a local server with made-up
  codes, where the stranger check is required, not optional, the DM is `accepted`, a request is
  never accepted, and the seeded reply is counted; a restart with the saved state greets and
  seeds nothing.

**Scripts in `plain-ops`.** `review-bot-status.sh` streams `plain-ops/scripts/launchagent.sh`.
That script keeps today's interface, **including the `-review` argument in the plist and in
`new-device`**: the installed binary and a rolled-back one need it. It always acts on
`plain-review-friend`, with or without `--review`, so it can never touch the dev friends' agent. Host aliases (`mac2`) resolve through the public
repository's `scripts/lib/plain-remote.zsh`, found by `PLAIN_REPO` (default `~/plainbrowser`); an
alias that does not resolve is an error, never a silent `ssh mac2`. `install` keeps the replaced
binary under a dated name (the last 3; nothing to keep on a first install); `rollback` stops the
agent, restores a named one and starts it.

**What stays public and why.** `auth/review.go`, `ops/review.go`, the `PLAIN_REVIEW_*` settings
and their tests: a sign-in path, which "check the code" must cover. The handles are visible in
the app. `app-review-guide.md` keeps its checklist, how the review sign-in works on the server,
and the notes on the server's own tests (`TestReview…`, `TestReviewSignIns`). What moves is the
operator's part: production's current state, where the bot runs, the Keychain item names, the
rotation and lockout steps. The same facts elsewhere move too: `docs/app-store-submission.md`
states production's state (`:98-105`, "no moderator"); the lead decides whether that whole
document moves. After P2 this design's section 4 moves to `plain-ops` as well.

**The running bot keeps working.** Its binary and LaunchAgent on the test Mac do not depend on
the source. **Do not reinstall it while the app is in App Review.**

**Order.** P1, public: the hooks, with review mode still in the tree but already in the overlay's
form (its own files, owning the `-review` flag and the `team` voice through `init`), so the same
files copy to `plain-ops` unchanged; the hook test; all tests pass. Then `plain-ops` is prepared from P1 and its `test.sh` passes (it starts the local server itself and fails if `TestReviewE2E` is skipped;
it runs again with `PUBLIC_SHA` at P2); status and
`bot-keychain` routing are smoke-tested from `plain-ops` (read-only `health`). Only then P2,
public: remove review mode, the two scripts, the `--review` branch and the runbook sections, and
fix every reference: `docs/app-store-submission.md:231-232,510,536-541,583-584`,
`docs/messages-prod-deploy.md:70`, `server/.env.example:80-81`,
`server/internal/ops/review.go:13,28,238`, `tools/plain-friends/state.go:97-98`,
`identity.go:20`, `main.go:109`. The friends' recovery messages (`main.go:147,154`,
`fatal.go:92`, `stream.go:552,560`) point at `tools/plain-friends/launchagent.sh`, which the dev
friends still use. Old entries of `docs/decisions.md` stay as written; a new entry records the
move.

## 5. What breaks if this is done wrong, and the test for each

| Failure | Test |
|---|---|
| The filter fails open | `wordlist` tests: each malformed value is an error (bad base64, bad gzip, cut gzip, a bomb under 64 KiB that expands past 256 KiB, bad UTF-8, no entry, a list with one valid and one Hangul-filler entry, each limit, a value of exactly 256 KiB accepted, a valid prefix followed by overflow refused). A byte-order mark before a `#` line is dropped and makes no entry. An empty list given to `app.Start` is an error and the database is never opened |
| The variable is parsed but not enforced | A flow test through `config.Load` and the app: a made-up word only in the variable is refused; a built-in word absent from the variable is accepted (replace, not merge). Rollout: the canary |
| The deploy refuses to start | Config tests: unset in dev, unset in prod (the error names `builtin`), `builtin` in prod. The order 0, a, b. `check-config` against production before the promote, required for this promotion |
| A word leaks | Tests capture the log, every error, `check-config` and `words encode` output for made-up entries: none appears |
| `words encode` | Round trip with `config.Load`; runs with no environment and no database; refuses folded duplicates and an innocent-sentence hit; exit codes |
| `set-words.sh` sets an empty value | A test with a stub `railway` on `PATH`: a failing encoder never calls it |
| Probing limit | Flow test: 10 refusals, then 429 for a clean post too; a refused post's counter survives its rolled-back transaction; clean posts never count; a retry of a stored comment still succeeds past the limit; concurrent refusals; the next day |
| The test friends lose a dependency | Public `tools/plain-friends`: `go vet ./... && go test ./...` after P1 and after P2; the hook test; `TestE2E` against `with-local-server.sh` |
| The review bot stops building or misbehaves | `plain-ops/scripts/test.sh` (section 4, "Private tests") |
| Documents or scripts point at moved things | After P2, `git grep -nE 'review-account|review-bot-status|[ '"]--?review\b|review mode|plain-review-|Keeping Plain Team up|The review accounts'` over `scripts/`, `docs/`, `.github/`, `server/`, `tools/` shows only `docs/decisions.md` history, the server's own review sign-in, and this file. Separately, a search for the moved facts ("no moderator", the bot's host). `.github/`, `scripts/testflight.sh`, the release scripts and `build/lane-rules.md` have no reference today |
| CI | The server job (`go vet`, `server/scripts/test.sh`) passes with no variable set |

## 6. Privacy policy and terms

No sentence changes. `terms.md:38` says "Plain refuses comments with words and links it does
not allow, and limits how fast anyone can post": true before and after, with no number and no
list. `privacy.md` does not mention the list, the bot or the review accounts.

## 7. Decisions for the lead and the owner

1. **No threshold moves** (recommended): none exists that hiding would protect.
2. **prod requires `PLAIN_BLOCKED_WORDS`** (recommended; both reviewers agree), against "start
   on the built-in list and alert".
3. **The probing limit**, 10 `blocked_text` refusals a day (recommended): without it the private
   list can be read out with a dictionary in minutes.
4. **Step c**: shrink the public list to about 25 entries (the owner's decision as given), or keep
   the 249 as a frozen public default (Codex): equal secrecy, since history keeps them, and dev
   and self-hosters keep today's filter. If c: the lead picks the entries.
5. **`plain-ops`** as a new private repository (recommended), against reusing `plain-mod`.
6. **Overlay** for the bot (recommended), against a copy or a library.
7. **Step d soon after** (recommended): without new private entries the move protects nothing.
8. **`docs/app-store-submission.md`**: move its production-state parts, or the whole document.

## 8. Reviews

Round 1 (2026-12-09), Codex and Neon, 9 blocking findings each, mostly the same. All taken:
validation by the matcher's own folding in a leaf package; no check after migrations; hosts
deferred; the canary for the equality proof; no pipe into Railway; fixtures and `server/` in the
export; scripts rewired; hooks per `Config` with a public test; `words` dispatched without
configuration; limits on the gzip; free probing (Codex), answered by the probing limit. Not
taken as given: Codex's "keep the 249 public" is decision 4.

Round 2: Neon 0 blocking, 7 minor. Codex 2 blocking, 5 minor: a list change needs a redeploy to
take effect (now in `set-words.sh`'s steps and step d); the gzip must be read to its real end,
or a cut value passes as a prefix (now in "Parsing"). Minors taken: the Railway link check, the
`DEPLOYED` record, the counter after the rollback, the launch script that cannot touch the dev
friends, review mode in overlay form from P1, `NOTICE.txt` beside the file, test additions. For
the implementation, not the design: both request-accept paths (`brain.go`, `receive.go`) in the
private test; a new-to-old binary rollback with kept state.

Round 3: Codex 0 blocking, 5 minor, carried into the implementation: `set-words.sh` names the
service and environment for the redeploy and checks which build it restarts; `DEPLOYED` is
written only after a proven start, so "last good" is always its newest entry; a refusal whose
count cannot be saved answers a server error, never `blocked_text`; `plain-ops/scripts/test.sh`
runs the three-form check on every proposed list; the private bot's gates (both accept paths,
two configurations at once, a rollback to the old binary with kept state) pass before any
install. Decision 4 stays open.
