# Plain Team: the app map, troubleshooting, the person's app state (plan, 2026-12-17)

Owner, 2026-12-17: "The bot should know info on each version (fine as it is). We need a smart way to
give the agent access to the inner workings, from a user's perspective, of the whole app, so the
agent can help users and debug with them — some things might be misuse — and as the last resort it
files a bug to me."

Phase 1 is built (lane team-map, 2026-12-17); phases 1b, 2, 3 and 4 are plan only. Every
user-facing string is a draft for the owner.

**Phase 1 as built (where it differs from the plan below, the code wins):**
- The map is its own file, `docs/help/map.tsv` (`row | names | does | shows | rules`), one or more
  lines per `coverage-code.tsv` row, keyed `<area> › <control>`, not new columns in
  `coverage-code.tsv`: splitting coverage rows would have broken the eval cases' `row` keys and
  the 3-cases-per-row rule. 440 lines over all 333 rows; the bot gets the 415 dev rows.
- Rule 9's stamp is the first 8 hex of the sha256 of the state-rules table line(s) of that key.
  Keys may hold "; ", so each ref ends at its `#<stamp>`. `help-build.sh --restamp '<row>'|all`.
- Rules 3 and 4 run on `does` and `shows`; rule 4 also on the coverage `where` the bot repeats.
- `--approve`'s digest covers the dev bundle and the bot's map together (old approvals no longer
  match; the lead approves once again).
- The full `<map>` block is about 400 tokens (8 rows of about 200 characters), not 200.
- One-word names ("Share", "Done") join the block only when the question writes them capitalised,
  as the app does; names of two or more words match in any case.
- Eval rows: `eval/cases/map.jsonl` (48: 34 English, 14 Spanish), no `article`, so the retrieval
  gate's rows are unchanged; `check_cases.py --map` checks each `row` is a real map row.

**Bottom line.** Build three layers on what already exists, smallest first:
1. **App map** (phase 1): one row per control, generated from the code-checked
   `docs/help/coverage-code.tsv` plus a short "when it shows" phrase, stamped against the
   `docs/state-rules.md` row it comes from, so a changed rule fails the lint until the map row is
   looked at. The bot gets the map rows of the articles it already retrieved: no new retrieval, about
   200 more tokens.
2. **Troubleshooting flows** (phase 2): about 12 short flows written as help articles of a new kind
   `fix`, each step either "this is how Plain works" (misuse) or "this should not happen" (a bug, so
   Send to Abe). Known bugs come from the bot's own confirmed report groups, so they close with the fix.
3. **App state card** (phase 3): the device card grows into an "app details" card of closed values
   only (switches, buckets, error codes, never a free string). One card per ask, Share or Not Now
   each time. Send to Abe carries the same rows, shown on its card.

## What exists today (code read on origin/dev e31e61185)

- **Help.** 134 articles; `scripts/help-build.sh` compiles the app's `help.json` and the bot's
  `help-<build>.json`. Release notes per build are fine as they are (owner).
- **Lints that already stop drift** (`scripts/help-lint.py`): rule 3, every quoted control name or
  `A › B` path is an app string; rule 2, every state-rules control has a coverage line; rule 6,
  every control the code makes has a row in `coverage-code.tsv` (334 rows: 313 covered, 20 `none`
  with a reason); rule 1, every `HelpPlace` id (46) has an article or a reason.
- **Retrieval.** BM25 over articles, top 3 (`assist/bm25.go`), 97.0 % on 940 held-out rows
  (`eval/last-retrieval.json`, bar 97 %). Embeddings exist on dev only.
- **Answer checks.** `assist/check.go` refuses invented places, versions, provider names. Eval grades
  faithfulness (`assist/faith.go`, gate 0.95). The runtime plain-word check is still a proposal
  (`team-assistant-next.md` §5).
- **The gate.** Production AI runs only while the eval records match the prompt hash, the
  answer hash (help without release notes, `AnswerHashOf`), the bot hash (every answer-deciding
  file of `assist/`, `bothash.go`) and the model. Any change to those shuts the gate until
  smoke, notes and retrieval are recorded again on the dev bot.
- **Device card and Send to Abe:** see part 3. Reports can be grouped (`feedback group confirm`);
  closing a group with `fixed_in` tells each reporter "That bug's fixed in Plain X" (`team_reports.go`).
- **What the app knows about itself.** `HelpPlaceContext` (page open, regular page, signed in,
  sheet items showing, downloads listed, icon changeable, tab layout applies, switcher opens): the
  card's Open uses it on the phone today, nothing leaves. `WriteFailures` logs failed database
  writes as site name + error domain + code, never a value. Signposts are not stored. No MetricKit.
- **Gaps.** The bot knows *how to do things* but not *when a control is hidden and why*, so "where
  did X go" often ends in "not sure". It cannot tell "you're in a private tab, so no Site Comments"
  from a bug. It sees nothing of the person's state but the device card's four rows.

## Part 1. The app map

**What it is.** One row per control the person can see, in the app's own words:
`control | where (A › B) | what it does | when it shows | when it hides, and why | article`.
Example: `Site Comments | Address bar › comment bubble | opens this site's public comments | on a
web page whose site can have a thread, when the bar has room | never in a private tab (by design);
not on Start, local or IP addresses, or a page that failed | site-comments`.

**Built from three sources, none written twice:**
- `coverage-code.tsv` already gives control, names, where and article, and rule 6 already proves
  the names are in the code. Add two columns: `does` and `shows` (one short phrase each, plain
  words, the hidden case marked "by design").
- `state-rules.md` is the truth for `shows`, but in engineering words (`ControlRules.…`). Each map
  row names the state-rules rows it depends on (`section | control`, one or more), and stores a
  short hash of each. A coverage row whose names show under different conditions (rule 6 accepts
  one surviving name per row) is split into one map row per condition, so one stamp never covers
  two rules.
- `help-build.sh` compiles the rows into a `map` array in every help bundle (bot copies only; the
  phone's on-device answers keep using articles).

**How it stays current, with no hand-kept doc that rots:**
- **Rule 6 grows:** a map row needs `does` and `shows`; a new control fails until it has them
  (already true for the row itself).
- **New rule 9, the stamp:** when the state-rules row a map row names changes, its hash no longer
  matches and the lint fails: "state-rules › Every bar control › Messages changed; check map row
  Messages, then `help-build.sh --restamp <row>`". The lane that changes a rule fixes the map in the
  same change, as lanes already do for coverage.
- **Rule 3 and 4 apply to the map:** names must be app strings, nothing internal (deny.txt,
  no CamelCase code names), so the engineering words in state-rules can't leak.
- **The approval covers the map:** `help-build.sh --approve` today hashes only the app's bundle
  (`scripts/lib/help_build.py`, `bundle(0)`). It must hash the bot's map and flows too, or a
  changed map phrase rides on an old approval.
- **Label census (phase 1b, nightly, `check.sh --all`, an aid, not a proof):** a new UI test opens
  each `HelpPlace` route in the few states the matrix already sets up (signed in and out, a page
  and Start, phone and wide), and writes the accessibility labels on screen to
  `docs/help/map-census.json`. The lint warns when a map row's name never appears in any state.
  It cannot see every state, so it warns rather than fails.

**How it feeds answers without bloating the prompt:**
- No new search. After BM25 picks the 3 articles, the bot adds map rows in a `<map>` block, at
  most 8 (about 200 tokens): first rows whose name is in the question, then the top article's rows
  in coverage order, then the others'. Some articles have more (`site-comments` has 13), so the
  order matters and is tested. Retrieval itself is unchanged, so the 97 % record keeps its meaning.
- A fallback for "where did X go" and "why can't I see X": when the question names a control from
  the map (exact name match, English names, as Spanish articles keep them), that row joins the block
  even if its article was not in the top 3. A name two rows share brings both.
- "Plain doesn't have X" still comes only from an article that says so. A name missing from the
  map is never proof: the map is partial evidence.
- Prompt rules (new "The map" section; moves the prompt hash): use `<map>` only for where a control
  is and when it shows;
  a "by design" hide is an answer, not a bug ("Site Comments isn't in private tabs. Open the page
  in a regular tab."); never name a control or place the map and articles don't have.

**How answers stay faithful:**
- `Check` treats map names and paths as known, like article names, and still refuses anything else.
- The faithfulness grader gets the map block as evidence.
- Eval rows (new file `eval/cases/map.jsonl`, about 80, English and Spanish): "where is X" for
  controls with no article of their own; "X is gone" for each by-design hide (private tab, Start,
  narrow phone, signed out, Tab Layout); a control that never existed (must say Plain doesn't have
  it, not invent one); one row per area at least; a control with more rows than the cap. `check_cases.py` checks every `row` field names
  a real map row.

**Cost.** About +200 input tokens an answer: +$0.00002 on gpt-6-luna. The census test adds about
4 minutes to the nightly run (phase 1b). No new service.

**Risks.** The `shows` phrases are written by people: the stamp forces a look, not a correct
phrase (the `--approve` read and Codex review cover it). 334 rows to fill once: a lane drafts them
from state-rules, the lead reads them. More text can pull the model off the articles: the adequacy
and faithfulness gates catch it.

## Part 2. Troubleshooting flows

**Where the problems come from.** Read now:
- `docs/feedback.md` open items a person can hit: a card's picture missing on a slow link, a chat
  header cut short in the side pane, a first tap in the iPad pane lost, a message that never sends,
  a new phone without history, countdown answers not obvious, notifications that don't come.
- Existing articles that are already half a flow: `message-not-sent`, `key-changed`, `icloud-full`,
  `page-errors`, `blocked-page`, `connection-not-private`, `notifications`, `new-phone`, `popups`,
  `permissions`.
- Not yet read, and needed before writing: the 28 retrieval misses of run
  `retrieval-20261217-073546`, the bot's `unknown` and `report` answers of the first week
  (the bot's counters by kind, no words needed), the Send to Abe subjects of the first week, and
  TestFlight feedback and crash themes from App Store Connect.

**First flows (about 12):** a page won't load; a site looks broken (blocking, cookie banners,
desktop site); a message won't send; messages missing on a new phone; no notifications; iCloud
items not on my other device; can't sign in to Messages; a friend can't find me; a control is
missing (the map does most of this one); sound or video stops; downloads; Plain is slow or
crashed.

**Format.** A help article with `kind: fix` and ordered steps in the body, each step one check
the person can do, with what each answer means:
```
1. Does the same page work in a private tab? no → step 2. yes → likely this site's saved data or a
   per-site choice: steps from the site-settings article. [likely]
2. Does it load with blocking off for this site? yes → the blocker broke it: how to keep it off
   for this site. [design] no → step 3.
3. Do other sites load? no → the connection, not Plain. yes → [bug]
```
- `[design]` ends the flow: Plain works this way; the bot says so kindly and how to get what they
  want. `[likely]` gives the likely cause and keeps Send to Abe one tap away (a test in a private
  tab narrows the cause; it does not prove it). `[bug]` ends it with Send to Abe. Each flow has at
  most 4 steps. Steps name only controls rule 3 accepts (the example's words are placeholders).
- Lints: the same rules 3, 4 and 5 (names are app strings, nothing internal; the step limit stands
  in for the 300-character answer limit), every `[design]` end names a map row with a by-design
  hide, every flow ends in `[bug]` somewhere.
- The phone's own help shows a flow as a normal article. The bot walks it one step per turn.
  Retrieval sees only this question and the previous one (`BuildRequest`, `assist/check.go`) and the
  thread keeps 6 turns (`MaxThreadTurns`), so a short reply ("no") would lose the flow. The bot
  therefore keeps the open flow's id and step with the thread (`assist_turns`, 24 hours, deleted
  with it): while a flow is open its article is pinned into the request, and the server, not the
  model, ends the flow after 4 questions with the report offer.

**Misuse or bug.** The flow decides, not the model's taste:
- Misuse: the answer matches a by-design map row or a step marked `[design]`. Say how it works.
- Bug: a step marked `[bug]`. The app details (part 3) only narrow the steps (skip "are you
  signed in?" when the card says so); they never decide "bug" alone, since a hide can have causes
  the details do not show (room in the bar, the kind of address).
- Known bug: the bot's confirmed report groups get a public-safe title from the owner
  (`feedback group confirm --title "Card pictures missing on slow connections"`). Open groups'
  titles go into the prompt as `<known>` (at most 10 lines). The bot may say "Abe knows about this
  one" and still offer Send to Abe so the person hears when it's fixed. A group closed with
  `fixed_in` leaves `<known>`; its fix gets a release note line like any other. Nothing is kept by
  hand.
- `<known>` titles change what the AI says but sit outside every hash today. They get the release
  notes' treatment: each title is told in production only after a record (`last-known.json`, a
  few rows per title on the dev bot, like `last-notes.json`) checked it at this answer and bot hash;
  an unrecorded title is left out.

**When to stop and offer Send to Abe.**
- A step lands on `[bug]`.
- Two steps answered and nothing fits.
- The person says it's still broken after a `[design]` answer: the `stillWrong` line already does this.
- A crash, lost data or a safety word: at once, no steps.
- Never more than 4 questions back in one problem. Today's rule "at most one question" becomes "one
  question per turn" for `kind fix` only.

**Tests.** `eval/cases/fix.jsonl` (about 60 rows, multi-turn, both languages): each flow's
`[design]` path ends without a report offer; each `[bug]` path ends with one; a person who says
"broken" with a by-design cause gets the cause, not a report; a known group gets "Abe knows";
no flow asks a fifth question. Go tests for `<known>` (only open, confirmed, titled groups; no
reporter data).

**Cost.** A flow article is the same size as today's articles. `<known>` adds at most 150 tokens.
Multi-turn flows mean more calls a person: about 3 more answers a problem, $0.0015. Inside the
monthly $10 cap at today's use.

**Risks.** A flow can talk someone out of reporting a real bug. Mitigation: Send to Abe stays one
tap at every step ("Or send it to Abe now."); the eval checks it is offered. Flows go stale as
features change: rule 3 and the map stamp catch renamed controls; a flow's behaviour claims are
checked by the owner's `--approve` read, not by a machine.

**As built (2026-12-18, team-fix-flows).** Where this differs from the text above, this wins:
- Plain Team is AI-only (owner, 2026-12-17): the bot says "the team" and offers Send to the
  Team; never "Abe knows", never a person. Read "Send to Abe" above as the report offer.
- The 12 flows above, `docs/help/fix-*.md`. A step reads "… [design: ref]. No: go to 3." and its
  Spanish "… No: pasa al 3."; help-lint rule 10 checks them. The bundle keeps the bare marks.
- Retrieval: the three best articles that are not flows, plus the best flow when it ranks in the
  top three. Flows are indexed by title, keys and answer only and stay out of BM25's statistics,
  so no how-to case moved (935/952 before and after); fix.jsonl's rows reach their flow 62/63.
- Every flow question carries the report offer (one tap at each step). The fifth question is the
  fixed line `flowEnd`: "Best to send this one to the team. Check this and tap Send to the Team."
- The "not yet read" sources: the retrieval run's misses are not in the repository (the held
  team-retrieval-98 work addressed them); the bot's counters and report subjects live only in
  the production database and were not read; TestFlight themes were skipped. The flow list is the
  one above.

## Part 3. The person's app state, with consent each time

**What exists.** The device card (4 rows, closed formats, 24 hours, in the policy). Send to Abe
sends a device class. Two gaps found in review, to fix whatever is decided here:
- The report's version, iOS and language are only length-checked (`parseReport`, `team.go`), not
  checked against `ValidateDevice`'s formats, so any short string reaches the store and the email.
  Fix: the same closed formats as `team_device`. A small bot change; it moves no hash.
- Device details are kept per account, so a Share on one phone informs answers on the person's other
  phones for the day (`assist/device.go`, `service.go`).

`HelpPlaceContext` and `WriteFailures` already compute part of what is needed, on the phone.

**What to build.** The device card becomes the **app details card** for the existing reason
`problem` (`version` and `screen` keep today's four rows). The card lists every row it will send, in plain words.
Share sends exactly those rows (`team_device` v2); Not Now sends nothing. One card per ask, same
caps (2 a day, none right after a no). No "always share".

**What may go (closed values only, no free text anywhere):**

| Row on the card | Values |
|---|---|
| Plain, iOS, model, language | as today |
| Signed in to Messages | yes, no |
| This tab | regular, private, no page |
| The page | loads, failed, blocked by Plain, reader, file (never which page) |
| iCloud for Plain | on, off, full, not signed in |
| Notifications | allowed, off, not asked |
| Tab layout, Page Appearance default | the setting's value |
| Content blocking on this page | on, off (never the site) |
| Low Power Mode, storage left | on/off; under 1 GB, 1–5 GB, more |
| Open tabs | 1–10, 11–50, more |
| Last launch | normal, crashed |
| Recent problems | up to 10 codes from the last day, like "message send failed (MSG-12)": each from a fixed list, with "once" or "several times" and "in the last hour" or "earlier today" |

- **Recent problems** is a new on-phone ring: a closed enum of problem codes (send failed and its
  error case, sync failed, a write failure's site, a page load error from a listed set of
  `NSURLError` codes, else "other", a sign-in step failed), at most 50 entries, 24 hours, in
  Application Support, never in a backup, never synced. Exact counts and times stay on the phone;
  only the buckets above leave. Fed from the places that already emit signposts or `WriteFailures`.
- **Last launch crashed** is a clean-exit marker (set at launch, cleared on background), no crash
  log. MetricKit crash reports are left out of v1: they hold stack frames and need their own review.
- Every value is chosen from a list in code (`TeamAppDetails.swift`, MessagesCore), so redaction is
  by construction: there is no field a URL, a name or a message could go into. The server checks
  each row against the same closed list (`device.go`) and drops the body on any unknown value
  (`device:invalid`), as it does today.

**What must never go:** page content, addresses, hosts or titles; history, favorites, reading list;
search text; messages, chat names, friends, handles or counts of them; contacts; photos and files
and their names; passwords and AutoFill data; location; IP; device ids, push tokens,
`identifierForVendor`; exact counts or times that fingerprint (buckets and hours only); the account
beyond what the encrypted envelope already says. A test (`TeamAppDetailsTests`) fails when the type
gains a `String` field that is not a closed enum.

**Where it goes and how long.** Encrypted to Plain Team, sent to the AI with the question in a
`<device>` block. Unlike today's device rows, app details are used **only for the asking phone and
for 1 hour** (a tab's state is stale after that; another phone's state is different), then deleted.
Also deleted with the chat (`team_forget`), with AI Answers off, with the account.
- **On the phone:** the card today stores its rows in the help log after the choice, Not Now
  included (`TeamChat.swift`). The app details card stores only the choice; the folded capsule
  says "Shared" or "Not shared" and keeps no values.
- **The owner's 30-day reading copy:** an answer that uses a detail ("you're in a private tab")
  goes into it like any answer shown. The policy words below say so. The prompt rule "never repeat
  them all back" stays.
- **The provider's safety tag:** each call already carries a per-account HMAC tag for the
  provider's abuse checks (`assist/grade.go` `SafetyID`). App details sent with it are linkable per
  account at the provider. The policy does not name this tag today; see decision 8.

**Send to Abe carries it.** The report card shows the same rows under the person's words, with
Edit to remove them ("Don't include app details"). Default: included, because the card shows it all
and Send is the consent. The report keeps them as long as the report (closed after 180 days, deleted
90 days later). The email to the owner holds the rows. Old builds send today's report unchanged.

**Draft privacy words (owner to approve; `docs/privacy.md` unchanged until then).** In the Plain
Team paragraph, replace "If Plain Team asks and you tap Share, it also gets your Plain and iOS
versions, your iPhone or iPad model and your language," with:
> "If Plain Team asks and you tap Share, it also gets what that card lists: your Plain and iOS
> versions, your iPhone or iPad model, your language, and a few facts about Plain on your phone
> (for example whether you are signed in, whether this tab is private, whether iCloud and
> notifications are on, and codes of problems Plain noticed in the last day). These are fixed
> choices, never a page, an address, a message, a name or a file. Plain Team uses them for an hour,
> for answers on that device only, then deletes them; an answer that uses one is kept with the chat
> for Plain's owner like any answer,"

and replace "When you tap Send to Abe, what the card shows (your words, a subject, the version of
Plain, the iOS version, your kind of device and your language)" with:
> "When you tap Send to Abe, what the card shows (your words, a subject, the version of Plain, the
> iOS version, your kind of device, your language and, unless you remove them, the same facts about
> Plain on your phone)"

Add to "On your phone only": "the last day's problem codes (what failed and when, never what it
was about); they leave only on a Plain Team card you Share or a Send to Abe you send, as described
under Plain Team." The consent card's device sentence becomes: "If you tap Share
when it asks, it also gets your Plain and iOS versions, your iPhone or iPad model, your language and
the details the card lists."

**Tests.** `device.jsonl` grows to about 70 rows: the bot asks with reason `problem` only for a
`report` or `fix` path, never for a how-to; it uses the rows ("You're in a private tab, so…");
spoofed or extra fields are refused (Go table tests); "details" typed into a message are ignored.
App: a unit test per row's source; the card on the matrix rows (largest text, Duo inner) with
frame strips for Share; the server's check equal to the app's closed lists (a shared fixture JSON).

**Cost.** About 80 more input tokens per answer with details. The extra call after Share exists
today. App work off the main thread (reads settings and the ring once, when the card shows).

**Risks.** Even closed values narrow who a person is a little (model plus iOS plus buckets).
Mitigation: buckets, no time finer than "this hour", a 1-hour life. A problem code could hint at
what the person did (a failed group-photo upload says they edited a group). Mitigation: each code
is listed in plain words in the `device-details` article, and the owner reviews the list once.

## Phasing and effort

| Phase | What | Effort | Moves | Records |
|---|---|---|---|---|
| 1 | App map: columns, stamp rule, approval digest, `map` in the bot bundle, `<map>` block, `Check`, map.jsonl | 3–4 lane days | answer hash (help JSON), bot hash (prompt.go, check.go, help.go), prompt hash | smoke, retrieval, notes on dev, then promote |
| 1b | Label census UI test, nightly | 1–2 days | nothing the bot sees | none |
| 2 | Flows (12), `kind fix`, flow state, lints, prompt section, `<known>` from groups, fix.jsonl | 4–5 days | answer, bot and prompt hashes | all three again, plus `last-known.json` per title |
| 3 | App details card: app side (rows, ring, crash marker), `team_device` v2, server checks, report rows and format checks, privacy words | 5–6 days, then owner approval of the words before any build shows it | bot hash (device.go, prompt.go), prompt hash, answer hash (the `device-details` and `report-problem` articles change) | the full set again: smoke with device rows, retrieval, notes |
| 4 | GitHub issues (below) | 3–4 days, later | nothing the AI sees | none |

Phase 1 alone gives the biggest win: "where is X" and "why is X gone" answered with the real
condition. Phase 3 waits on the owner's privacy words; phases 1 and 2 need no new policy words.

Each phase is one bot build: the full eval on the dev bot, new records, then promote; production's
gate stays shut until then. Go tests on workdesk, app tests through `scripts/check.sh`.

## Later: GitHub issues (compatible next step)

The owner's future plan: the bot files reports as issues and tells reporters when they move.
This plan already builds the pieces:
- The **confirmed group** is the issue. Its owner-written title is the issue title. The body holds
  only aggregates: report count, builds, iOS versions, models, the app detail rows that most
  reports share, and the `[bug]` step of the flow that led there. Never a person's words, account or
  report number. If the public repository is used, this stays strict (decision 6).
- The bot opens the issue when the owner confirms a group (`--issue`), and watches it (poll every
  10 minutes; a webhook needs a public endpoint the bot does not have today). Closed with a "fixed in
  <build>" label: the existing `fixed_in` path sends "That bug's fixed in Plain X" to every reporter
  who agreed to hear back. An owner comment marked `public` goes to them as his reply.
- Needs: a fine-grained GitHub token with issues write on one repository, kept in Railway variables.
  Reports carry `contact` (always true today); a real "tell me when it's fixed" choice may follow.

## Decisions for the owner (recommended default first)

1. **App details on the Send to Abe card:** included by default, removable with Edit. (Alternative:
   off by default, a "Include app details" switch.) Recommend included: the card shows it all.
2. **Recent problem codes:** sent as part of app details. (Alternative: leave them out of v1.)
   Recommend in: they are what tells misuse from a bug.
3. **"Abe knows about this one":** the bot may say a bug is known when an open confirmed group
   matches. (Alternative: never say it.) Recommend yes, without dates or promises.
4. **The privacy words in part 3:** approve as drafted, or edit.
5. **Last-launch crash flag:** yes; MetricKit crash logs no. Recommend as is.
6. **GitHub issues** in the public repository with aggregates only, or in a private one.
   Recommend a private repository: no risk that a title or a count says too much.
7. **Flows multi-turn:** the bot may ask up to 4 short questions in one problem. Recommend yes.
8. **The provider's safety tag in the policy:** today's policy says Plain Team never sends the
   account; each call carries a per-account HMAC tag (`SafetyID`). Recommend adding: "and a
   random-looking tag, the same for your account, that it uses only to catch abuse". This is true
   today, before any of this plan.

The flow list in part 2 is a first guess until the sources marked "not yet read" there are read.

## Owner decisions (2026-12-17)

Decisions 1-3 and 5-8: the recommended defaults. Decision 4 (privacy words): to approve with the final text when phase 3 is built.
