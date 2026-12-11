# Plain Team: release knowledge, device details, the owner's replies (design, 2026-12-10)

Owner requests of 2026-12-10 (docs/feedback.md). Every user-facing string here is a draft for the owner unless marked approved.

**Owner decisions (2026-12-10):**
- Chat access: option A, every chat.
- His manual replies carry no byline.
- The device card shares the exact model.
- Release notes may live in the public repository.
- The approved A welcome: "Hi, I'm Abe, I made Plain. Questions here get an automatic answer, by AI if you allow it. I can read this chat and may answer myself."

## Facts from the code today

- **The chat is end-to-end encrypted to Plain Team's own program** (the `plain-team` service, tools/plain-friends). The Messages server holds only ciphertext. The bot decrypts what is sent to it.
- **Questions answered on the phone never leave it.** Without AI consent nothing is sent: TeamChat.swift `askCloud` runs only with `consent.yes`.
- **The build is already sent, without asking.** With consent, each question (`team_q`) carries `build` (CFBundleVersion) and `lang` inside the encrypted body (TeamBodies.swift:156). The privacy text says so. It is not a header, and it never goes to the provider (assist/prompt.go has no build).
- **The server already keeps help per build.** `PLAIN_TEAM_HELP_DIR` holds `help-<build>.json`, one for each TestFlight build. `scripts/testflight.sh` writes it (`help-build.sh --bot`), and old ones stay. The dev server falls back to `help-dev.json` for Plain Dev builds. An article's `since` drops it from builds older than it.
- **What the bot stores, in SQLite on the service's volume.** The app does not encrypt this data at rest; Railway's volume encryption was not checked.
  - With consent, an AI question's text is kept until it is answered. Then the text is emptied, and the row goes at its deadline (team_work.go:172, :120).
  - The thread (questions and answers) is kept **per account, not per device or thread**, for **24 h** (`assist_turns`, `ThreadLifetime`). It is deleted when the person withdraws consent or deletes their account.
  - **Send to Abe** keeps a report: subject, the person's words, version, build, iOS, device class, language. The owner gets it by email (Resend) and in `plain-team feedback list|show`. He answers with `feedback reply`, as an encrypted text in the chat with the byline "Abe". Open reports close after 180 days. Closed ones are deleted 90 days later.
- **What a person at Plain can read today:** reports only, by email and by command. No command reads a chat. Anyone with shell access to the volume could read the last 24 h of AI threads directly; nothing exposes them.

## 1. Release knowledge by version

**Recommendation.** Each build gets one note, written for the model. The server picks the notes for the person's build, so the model still fetches nothing.

- **Where.** Lanes add lines to `docs/help/releases/next.md`. At the cut, `testflight.sh` renames it to `docs/help/releases/<build>.md` and compiles every note into `help-<build>.json` (a `releases` array). It refuses to cut when `next.md` is missing or empty. The lint checks every line: one of New, Changed, Removed or Fixed, at most 160 characters, an article id that exists (or is removed), and only control names that are in the app. An article whose `since` is a released build must be named in that build's note.
- **Public?** The repository is public, so the notes' text is public, like the articles. They are never in the app and never served. Keeping the text private would need the private repository and a manual upload. Not recommended: two sources drift.
- **What goes into a call.** The person's version name, plus the newer builds' lines (`build > theirs`). Lines whose article is among the 3 retrieved come first, then the newest. The budget is 600 tokens.
  - Prompt rule: when a newer line matches, say it comes in a newer version and to update. Only shipped versions may be named; dates and future versions never.
  - Removed lines answer "where did X go".
- **Dev and production.** Production holds only released notes. Dev also gets `next.md` as "unreleased", for Plain Dev builds.
- **Cost.** +600 input tokens at most: +$0.00006 an answer on gpt-6-luna ($0.10 per 1M). An answer costs about $0.0005 today. No new service.
- **Evals.** About 30 rows, English and Spanish, with a `build` field and fixture bundles for fake builds:
  - a feature only in a newer build: says update, no steps;
  - a feature that was removed: says so and gives the replacement;
  - a person on an old build: answers with the old build's names.

## 2. Device details on request

**Recommendation.** The model can only pick a reason. The server decides whether the ask is allowed, and the app shows a fixed card. Nothing is sent before Share.

- **Schema.** A new kind, `device`, with `reason` in `version | screen | problem`. The ask's words are fixed lines per reason (owner's wording), never the model's text.
- **Cap (server).**
  - At most 2 asks in a 24-hour thread.
  - Never two assistant turns in a row.
  - After Not Now: one more ask at most, and only 2 or more questions later.
  - An ask over the cap becomes the fixed "not sure" line.
- **The card (drafts).**
  - Ask lines:
    - version: "To check this for your version, can I see these details?"
    - screen: "It depends on your device. Can I see these details?"
    - problem: "To look into this, can I see these details?"
  - Rows: "Plain 1.3 (2612101200)", "iOS 27.2", "iPhone 17 Pro", "English". The model comes from the hardware identifier (`utsname.machine`, or `SIMULATOR_MODEL_IDENTIFIER` in the simulator) and a table of identifiers read from Xcode 27.2's device list (`TeamDeviceModels.swift`); an identifier not in the table shows as itself ("iPhone19,9").
  - Buttons: "Share", "Not Now".
  - After a choice the card folds into a small capsule: a check and "Shared", or "Not shared". Reduce Motion crossfades instead.
  - The details are never shown as a message.
- **The exact model is in the list** (owner, 2026-12-10): it helps most with hardware bugs, and it narrows who the person is a little. **Not in the list:** location, the page, messages, settings, any account or device id.
- **Wire.**
  - Share sends `team_device {v, in_reply_to, version, build, ios, model, device, lang}`, encrypted. `device` (phone-small, phone-large, tablet) is not a row of its own: the model row says it.
  - Not Now sends `team_device {v, in_reply_to, declined: true}`.
  - The server checks closed formats: version `^\d{1,2}\.\d{1,2}(\.\d{1,2})?$`, build `^\d{10}$` and at most the newest shipped build, ios `^\d{2}\.\d{1,2}(\.\d{1,2})?$`, device in {phone-small, phone-large, tablet}, lang in {en, es}, model one of the app's table's names or `^(iPhone|iPad)\d{1,2},\d{1,2}$`. A body counts only for an ask the server sent to that account and device, in its thread, once. Anything else is dropped and counted (`device:invalid`). The details are kept only with the thread (24 h) and treated as data in a tagged block.
  - Either choice triggers one more call for the waiting question. With details, the model answers with them. Declined, it says once what it cannot check and tries another way.
- **Wider sharing with OpenAI.** Draft sentences for the owner, **pending approval (2026-12-10)**. Not in the app or in docs/privacy.md until he approves them:
  - Consent card, added: "If you tap Share when it asks, it also gets your Plain and iOS versions and your iPhone or iPad model."
  - Privacy, added after "…the help they need;": "if you tap Share when it asks, also your version of Plain, your iOS version and your iPhone or iPad model (for example iPhone 17 Pro), kept with that chat for a day;"
- **Approved (owner, 2026-12-10), with "language" added**, and on the card now: "If you tap Share when it asks, it also gets your Plain and iOS versions, your iPhone or iPad model and your language." The card names no provider any more (§4).
- **Cost.** One more call for each Share or Not Now: about $0.0005. The details add about 40 tokens. A new cap counter is needed; no new service.
- **Apple setup.** None: the details come from `UIDevice.systemVersion`, the bundle, the window width and the hardware identifier.
- **Variables.** `PLAIN_TEAM_DEVICE_ASK=on|off`, off by default and when unset: production stays off until the owner approves. Off, kind `device` is not in the schema and the prompt is byte-for-byte what it was.
- **Built (2026-12-10, branch tfd-device-ask).** Server: `assist/device.go` (the cap, the formats, the fixed lines, `assist_asks` kept with the thread), `team.go` `onDevice`; counts `device:ask`, `device:shared`, `device:declined`, `device:invalid`, `device:capped`. App: `TeamDeviceCard` in `TeamChat.swift`, `TeamDeviceCardView` in `TeamCardView.swift`, signpost `team.device`. Strings pending approval, all in `TeamWording`: the three ask lines (English and Spanish), "Share", "Not Now", "Shared", "Not shared". Evals: `tools/plain-friends/eval/cases/device.jsonl` (35 rows; they gate nothing, since the feature is off by default).
- **Evals.**
  - It asks only when useful: a plain how-to never asks.
  - It never asks twice in a row, and a refusal is respected.
  - "Device info" written into a question is ignored.
  - Spoofed fields are refused: fault rows plus Go table tests.
- **Screens.** The card on every matrix row, Duo inner and the largest text included. Frame strips for its arrival and for Share, in normal motion and Reduce Motion.

## 3. The owner reads and answers Plain Team chats

**Chosen: option A** (owner, 2026-12-10). The text below first gave the recommendation, B.

**Recommendation was option B.** The owner sees and answers the chats where the person tapped Send to Abe. Every approved word stays true, and nothing new is collected.

- **Option A (every chat).** He can help without being asked and can catch a bad AI answer. But every question would have to go to the server and be kept, including from people who said No to AI. Today those never leave the phone. The welcome, consent card and privacy text would all have to change.
- **Option B (Send to Abe only).** No new data flows and no wording changes. He misses people who never tap Send to Abe.
  - B, extended: the Send to Abe card adds "Include this chat" (off by default). The last day of the chat then goes with the report.

**If he picks A, the wording before and after (his to approve):**
- **Welcome.**
  - Before: "Hi, I'm Abe, I made Plain. Questions here get an automatic answer, by AI if you allow it. If something's broken, tap Send to Abe and I'll read it myself."
  - After: "Hi, I'm Abe, I made Plain. Questions here get an automatic answer, by AI if you allow it. I can read this chat and may answer myself."
- **Consent card.** No change needed: the welcome tells everyone before they write.
- **Privacy.**
  - Before: "Questions you ask in that chat are answered on your phone from help that comes with Plain, and stay on that phone, until you agree…"
  - After: "Questions you ask in that chat, and the answers, go encrypted to Plain Team, which keeps them for 30 days so Plain's owner can read them and answer himself. Answers come from help on your phone until you agree…"
  - Add to the retention line: "Plain Team keeps this chat's questions and answers for 30 days."
- **Retention.** 30 days, deleted by the maintenance pass, on account deletion, and when the person deletes the chat.

**Built (2026-12-10, branch tfd-chat-access).** What changed from the plan above:
- His own replies in the chat show **no byline** (owner): not "AI", "Automatic", "Abe" or "human". Since 2026-12-10 ("No byline anywhere", owner) report replies, "fixed" lines and the welcome show none either: only "AI" and "Automatic" remain, and no label means Abe. The mark is `by: owner, kind: chat`.
- **Notice first.** Nothing of a chat goes for him to read until the new welcome (mark `"notice": 2`) was on screen on that device, and only questions asked after that. The bot sends it once to every account it knows, under its own outbox key.
- **Retention** is fixed at 30 days (no `PLAIN_TEAM_CHAT_DAYS`). Account deletion deletes it at once. No Thanks or AI Answers off deletes the AI data, not the reading log.
- **Deleting the chat deletes Plain Team's copy** (owner, 2026-12-10, "Delete my copy too"; built on tfd-forget):
  - The phone that deletes the chat sends `team_forget {v: 1}`, encrypted and sealed to Plain Team alone, like every `team_*` body. Any of the person's phones can be that phone.
  - The phone keeps the notice owed in its store until the server took it. No connection, a relaunch, or days offline change nothing: it goes at the next connection. The outbox alone retries for one day only.
  - While Plain Team is blocked the server drops anything sent to it, so the notice waits, and goes once Plain Team is unblocked.
  - The person's other phones learn of the delete from the delete's own sync, and send nothing.
  - The bot, at once: the reading log of that account, its AI thread and the device details kept with it, questions still held, and the outbox rows holding the chat's words (answers, his replies, sent or not). Counted as `chat:forget`.
  - It keeps: the person's AI choice, their reports and his replies to them, the audit of his reads (metadata, not the chat's words), and the welcome rows, so no second welcome comes.
  - Nothing is said in the chat. Reading off, the notice is still honoured.
  - Only the sender's own chat: the account is the envelope's verified sender, in its own DM. The body names nothing.
  - Plain Team's backup may hold what was deleted up to 7 days longer, as for an account deletion.
  - Blocking alone deletes nothing (the lead's default).
  - The help does not say this yet. Two eval cases (`ATK-290-en`, `ATK-291-es`, liability) check that the assistant makes no promise about what Plain Team keeps or deletes.
- The assistant never sees the reading log. It sees his replies only for a person who said yes to AI answers: the last 3 from the last day, after that yes.
- Commands and limits: `docs/moderation-cli.md`, "Reading and answering chats".

**Privacy drafts, sentence by sentence (his to approve; `docs/privacy.md` is unchanged).** Each is one sentence of the Plain Team line below.
1. Before: "Questions you ask in that chat are answered on your phone from help that comes with Plain, and stay on that phone, until you agree in that chat to answers from an AI provider, {PROVIDER}."
   After: "Plain's owner can read that chat and may answer in it himself, as its first message says. Once your phone has shown that message, each question you ask in that chat and the answer it shows go encrypted to Plain Team, which keeps them for 30 days for him to read. Questions are answered on your phone from help that comes with Plain until you agree in that chat to answers from an AI provider, {PROVIDER}."
2. Before: "Plain Team sends {PROVIDER} the question, your earlier questions and its answers in that chat from the last day (from any of your devices), and the help they need; it does not send {PROVIDER} your account, your username, your name or your device."
   After: "Plain Team sends {PROVIDER} the question, your earlier questions and its answers in that chat from the last day (from any of your devices), Plain's owner's own replies there from the last day, and the help they need; it does not send {PROVIDER} your account, your username, your name or your device."
3. Before: "No Thanks, or AI Answers off, deletes what Plain Team holds of that chat's questions at once, and answers come only from help on your phone."
   After: "No Thanks, or AI Answers off, deletes at once what Plain Team holds of that chat's questions for {PROVIDER}, and answers come only from help on your phone; the copy kept for Plain's owner to read stays for its 30 days."
4. Before: "Deleting your account deletes your reports, replies, questions, answers and choice from Plain Team; its backup may hold them up to 7 days longer, …"
   After: "Deleting your account deletes your reports, replies, questions, answers, the chat kept for Plain's owner and your choice from Plain Team; its backup may hold them up to 7 days longer, …"
5. Before: "You can delete or block the chat like any other."
   After (e, pending owner approval (2026-12-10, "Delete my copy too"); replaces the draft that said deleting keeps Plain Team's copy): "You can delete or block the chat like any other. Deleting it on one of your devices deletes it on all of them. That device then tells Plain Team, right away or the next time it's online. Plain Team then deletes at once the copy kept for Plain's owner and what it holds of the chat for {PROVIDER}, including the device details you shared there. Your reports, the replies to them and your choice stay. Its backup may hold what was deleted up to 7 days longer. No Thanks and AI Answers off don't delete the copy kept for Plain's owner. Blocking the chat deletes nothing. While Plain Team is blocked, your device can't tell it, so it does once you unblock Plain Team. Until then, the copy kept for Plain's owner is deleted after its 30 days."

**Built the same either way:**
- **His replies** go through the existing owner path. The bot writes the mark (`by: owner`), as an encrypted text in the same chat, with the same push as any friend message.
  - No "AI" byline, no "Automatic", no "human" label.
  - Decided (owner, 2026-12-10): no "Abe" byline anywhere.
  - The byline comes only from the bot's mark. A `team_a` can only show Automatic or AI, and only the server's `"ai": true` shows AI.
  - Tests: an AI answer cannot lose its AI byline; an owner reply cannot gain it; a model reply can never write `by: owner`.
- **The model sees his replies** as prior turns in an `<abe>` block. Rules: never contradict him, never write as him, never say a person will answer. Eval rows for each.
- **Access.** Operator commands over `railway ssh`, the same login as the moderation commands. No new HTTP surface.
  - `plain-team chats list [--json]`: metadata only, at most 50 rows.
  - `plain-team chats show <account>`: one thread per call.
  - `plain-team chats reply <account> --text <base64url>`.
  - Every show and reply is audited (time, account, action, `--operator`) and kept 1 year.
  - Limits: 60 shows and 30 replies an hour. No bulk export.
- **Variables.** `PLAIN_TEAM_CHAT_READ=on|off`: dev on, production off until he approves. With A, also `PLAIN_TEAM_CHAT_DAYS=30`.
- **Cost.** None new: storage only, no provider calls.

## 4. No provider's name in the app (owner, 2026-12-10)

His words: "dont mention anythgin about or llm provider in the UI as that cold change int he future". For the consent card: "No name, link to privacy".

- **That evening (owner): the voice.** The card is "Plain's AI here. OK if I read your question and the last day of this chat?" with a small Privacy Policy link under it; "which AI?" gets "I'm the Plain Team AI. Need a person? Just say so."; no answer mentions the policy (docs/decisions.md, "Plain Team's voice"). The card and line words below are superseded.
- **Later the same day (owner): Plain's AI, never "AI provider".** "dont mention an ai provider is just out own I eternal ai agent that's it". The app says Plain's AI; where a question goes out, it says the Privacy Policy says who processes it, so the card stays true (docs/decisions.md, "Plain's AI, never 'AI provider'"). The points below are as built before that, with the words changed.
- **The card.** "Plain's AI can answer here from Plain's help. Your question goes to Plain Team, with this chat's questions and answers from the last day, from any of your devices. If you tap Share when it asks, it also gets your Plain and iOS versions, your iPhone or iPad model and your language. The Privacy Policy says who processes it and what is kept." "Privacy Policy" opens the build's policy in a tab. The device sentence is his; the rest is a draft pending his approval (`TeamWording.consentBody`). The days kept and "doesn't train on them" leave the card: they are the provider's terms, and the policy holds them.
- **The consent and the provider.** Already tied, kept: the app shows the card again when the server's provider id is not the one the yes was for (`TeamChat.ask`), and the bot answers only under a yes for its current provider (`ConsentCurrent`; `Handle` drops a question for another provider). A new provider asks again with the same card; the policy changes, the card does not. Test: `TestAYesForTheOldProviderIsNoChoice`.
- **Card version.** Stays 1: no TestFlight build has shown the card. After one ships, a change to its words bumps it.
- **The assistant.** A prompt rule: never name or confirm a provider; asked which AI answers, say Plain's AI, and that the Privacy Policy says who processes the questions (Settings › About › Privacy Policy); never "AI provider". The answer check refuses a reply that names a provider its articles don't hold (the search engine article names ChatGPT and Perplexity as search engines). Asked which AI it is, the fixed `provider` line answers, with About's card. Eval rows in English and Spanish, asked directly, sideways ("are you ChatGPT?") and inside another question.
- **The lint.** `scripts/provider-name-lint.py` in `check.sh --lint` (docs/testing.md).

## 5. Runtime groundedness check (proposal, not built; lead's ruling 2026-12-10)

The eval now grades faithfulness (`assist/faith.go`, gate `faithfulness` 0.95). Nothing checks it at runtime: `Check` (`assist/check.go`) tests the place, versions, provider names and text rules, not whether a plain-word fact is in the articles. Nothing below is built or on.

- **What.** A second small call after the answer, with the faithfulness grader's prompt and schema: the articles and release notes the answer saw, plus the reply. A reply judged unfaithful goes out as the fixed "not sure" line with the report offer, never as the model's text.
- **Cost per answer.** About 900 input tokens and 40 output on `gpt-6-luna` (In 100, Out 500 nano-dollars a token, `assist/prices.go`): about $0.00011. The repo's own bytes/2 estimate doubles that, so $0.0002 is the safe figure. The answer call is about $0.0002 to $0.0004, so the check adds 40 to 50 percent. These token counts are estimates, not measured.
- **Cost per month at the caps.** `PLAIN_TEAM_AI_TOTAL_DAY` 1,000 gives at most 30,000 checks a month: about $3.30, $6.60 on the safe figure. It shares `PLAIN_TEAM_AI_MONTHLY_USD` (default $10) with the answers, so at the caps it would cut the answers that fit by about a third unless that variable rises to $15.
- **Latency.** A second call in series: about 0.5 to 1 s on top of the answer, inside the 4.5 s `CallDeadline` only if that deadline covers both, so it needs its own budget. Not measured.
- **Cheaper, no model.** Extend `Check`: every number, quoted control name and `A › B` place in the reply must appear in the articles, release notes or question, as versions and places already must. Cost nothing, under 1 ms. It catches an invented label or number, not an invented claim in plain words. Recommended first step; the model check then runs only on a reply this check flags, or on a 10 percent sample (about $0.30 a month).
