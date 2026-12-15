# App Review guide

This is what App Review checks in an app like Plain, and how Plain meets each check. Written
2026-12-07 for the 1.0 submission. Nothing was submitted.

- The listing and its fields: `docs/app-store-submission.md`.
- The privacy and entitlement audit: `docs/app-store-readiness.md`.
- The review accounts' design: decisions, "App Review: the review accounts".

**Bottom line.** Every check below is met in code or the listing, except the ones marked Owner,
Lead or Gap. They fall into four groups:

1. **Apple's rules.** Met, with one judgment call: Messages are end-to-end encrypted, so the
   server can't filter them (1.2, Watch).
2. **Operations.** Production must run the server with the review variables. Before submitting,
   the lead checks that production has a moderator (else a report pushes nobody); reports need
   an answer within 24 hours, during review and after.
3. **Owner items.** Web-UI items only. The notification filtering entitlement no longer gates
   1.0 (owner, 2026-12-09): 1.0 ships without it and the first update after the grant adds it.
4. **Review aids.** A sign-in video helps a reviewer who misreads the fixed code (risk 1).

## Top risks, in order

1. **2.1(a), the reviewer can't sign in.** One 2026 report: an app was rejected as "unable to
   receive verification code by email" even though its notes gave a fixed code. Plain's answer:
   - the code goes in the Password field, not only in the notes;
   - the notes' first lines say no email arrives, and give the code again, as Apple asks;
   - a screen recording of the sign-in and Messages goes in the Attachment field (Gap 3).
2. **1.2, user-generated content.** Messages and Site Comments are user-generated content.
   Apple's four requirements:
   - a filter for objectionable material;
   - Report, with timely responses;
   - Block;
   - published contact information.

   Reviewers often also ask for terms with zero-tolerance wording, and for action within 24
   hours (one 2025 rejection). Plain has all of these. Its 24-hour promise is its own, and holds
   during review and after. The open point: Messages can't be scanned (E2EE). Plain's stand-ins
   are the request gate, send limits and report-based moderation. Apple has approved encrypted
   messengers that work this way, but no rule exempts them (Watch).
3. **The backend is off or closed during review.** 2.1(a) says "turn on your back-end service!"
   Production needs this branch deployed, sign-ups open and under `max_accounts`, the away switch
   off, and the review variables set.
4. **Notifications look stale.** The notification filtering entitlement (N86APMPNY9) is not
   granted yet, so an unsent or edited message's notification stays in Notification Center. 1.0
   ships this way (owner, 2026-12-09), and the review notes say so ("Notifications", below). No
   guideline asks for more; a reviewer sees it only with two devices.
5. **The privacy label doesn't match the app** (5.1.1, 5.1.2). The table in the submission doc
   matches the code and `PrivacyInfo.xcprivacy`. It is published by hand in the web UI, and a
   missed tick shows up as a mismatch.
6. **Post View against the default-browser rule: closed (owner, 2026-12-09).** A link from
   outside Plain loads its own page; Post View is only for links met inside Plain
   (`docs/decisions.md`, "Post View: a link from outside loads its page").
7. **iPad.** The app runs on iPad, so it is reviewed there. Wording and popover anchors were
   checked on 2026-12-09; the lead's fresh-install pass on an iPad is in the submission doc,
   "Lead-only checks".
8. **Found by the independent risk audit of 2026-12-09** (`build/store-1-0-proof/review-risk-audit.md`,
   with prepared answers to twelve reviewer questions): the CloudKit production schema, the
   background-audio steps, the AI line. Each is in the notes or in "Lead-only checks".
9. **5.1.2(i), the consent card names no processor (owner, 2026-12-10; lead, 2026-12-15).**
   Plain Team's consent card says "Plain's AI here. OK if I read your question and the last day of
   this chat?" with a Privacy Policy link, and no "Processed by" line. Some 2025-2026 reports say
   review asked for the third party on the consent screen itself. Plain's answer: the card asks
   before anything leaves the phone, and its link opens the policy, which names the company that
   processes the questions and how long it keeps them (filled on the server from
   `PLAIN_TEAM_AI_PROCESSOR_<PROVIDER>` and `PLAIN_TEAM_AI_RETENTION_DAYS`). If review still asks,
   a name on the card is the owner's call.
10. **Queue time.** Apple says 90 % of submissions are reviewed within 48 hours. Developers
   reported 10 to 15 day queues in October 2026. Plan for a week.

## Checklist

Status words:
- **Done:** true in the code or the listing.
- **Lead:** a step in "The review accounts" below.
- **Owner:** only the owner can do it.
- **Gap:** see the Gaps section.

### 2.1 App completeness

| They look for | How Plain meets it | Status |
|---|---|---|
| A working demo account that "must not expire", in Review Information. Details of extra accounts go in the notes | `@plain.review`: the address in User Name, the fixed code in Password. The code never expires; only a rotation changes it. Plain Team is the second account and is named in the notes | Lead |
| No email or SMS step the reviewer can't complete | The review address gets no email; its code is fixed (`auth/review.go`) | Done |
| The backend is live during review | Deploy this branch to production. Sign-ups open, under `max_accounts`, away switch off (readiness B6) | Lead |
| Every feature reachable, nothing hidden (2.5.19) | The notes give the path to each feature (checked against the code again on 2026-12-09, after the page sheet was simplified: Site Comments is the comment bubble in the address field or More, then Comments). People Nearby needs two phones on one Wi-Fi network; the notes say so and name the other two ways to add someone | Done |
| Specific notes for new features (2.3.1(a): "generic descriptions will be rejected") | Notes in `docs/app-store-submission.md`, one block per feature | Done |
| A demo video for setups that are hard to reproduce | `build/review-video/plain-review-demo-v3.mp4` (103 s, 2026-12-08): sign-in, Plain Team, Post View and a link card, Site Comments, AutoFill. Not yet attached (Gap 3) | Lead |

### Browser and default browser (2.5.6; the default-browser requirements)

| They look for | How Plain meets it | Status |
|---|---|---|
| WebKit for all web content | `WKWebView` only; no `UIWebView` | Done |
| http and https in `CFBundleURLTypes` | Present | Done |
| On launch, a field for a URL or search | The browser opens on the search field. The intro is skipped when Plain opens for a link | Done |
| Goes straight to the requested page, with nothing injected | Content blocking only hides or blocks, as Safari's blockers do. Dark Pages is off by default | Done |
| None of the usage strings that bar a browser (`NSPhotoLibraryUsageDescription`, `NSLocationAlways…`, `NSHomeKit…`, `NSBluetoothAlways…`, Health) | None. `NSPhotoLibraryAddUsageDescription` only | Done |
| No Universal Links claimed | Only `webcredentials:` | Done |
| The entitlement on the shipped bundle id | `Plain.entitlements`. The prompts are on only where the entitlement is | Done |

Apple has no rule that the notes must describe default-browser behavior. The notes still have
one line on it, so the reviewer knows what to expect.

### 1.2 User-generated content (Messages, Site Comments)

| They look for | How Plain meets it | Status |
|---|---|---|
| "A method for filtering objectionable material" | Comments: a word filter (249 terms, LDNOOBW, trimmed), a link filter, duplicate and rate limits. Messages are end-to-end encrypted, so the server can't scan them. Instead: a stranger's request carries one text until accepted, three declined requests stop that person, and there are send limits | Comments: Done (the filter deploys with the server). Messages: **Watch**, no rule exempts encrypted chat |
| Report, with "timely responses" | Message: touch and hold, Report…. Chat: list row menu or the chat's info. Requests: •••. Comment: menu, Report; or the username, then the person card's •••, Report… (it reports that comment). A group's photo and name are set by its members and are end-to-end encrypted like messages: Report on the chat reports the group and the chosen messages (a report carries no profile or group photo; say so if asked). A push reaches the owner for each report; with `PLAIN_REPORT_ALERT_EMAIL` set, an email alert (bursts coalesced) and a daily digest of open reports, with a LATE line at 20 hours (`docs/messages-moderation.md` §6.1a). `plain-server reports summary` and the moderation terminal app show every open report and its age. In Site Comments, reports from 3 established accounts hide the comment at once until a person restores or removes it (§5.5) | Done (email: once the address is set) |
| Acting within 24 hours, removing the content and ejecting the user (reviewers' wording; Apple's rule says "timely") | Terms: "Plain reads every report and acts within 24 hours: it removes content that breaks these rules and ends the accounts of people who post it." `comments remove` and `ban` cover all 11 rules of the terms. Nothing bans by itself | **Owner**: during review and for as long as Plain ships |
| Block abusive users, and their content leaves at once | Chat menu, Block. Requests' •••. Comment menu, "Block @user" (their comments leave the view), or the username, then the person card's •••, Block. A block stops content both ways at the server | Done |
| Published contact information | `/support` (also the App Store Support URL), About > Support, the ban notice | Done |
| Terms with "no tolerance for objectionable content or abusive users", agreed before posting | `docs/terms.md` §"Plain does not tolerate objectionable content or abusive users". The sign-in form links it: "By continuing, you agree…" | Done |
| No random or anonymous chat ("Chatroulette-style") | Signed-in, persistent usernames. No directory or matching. People Nearby shows only people on the same Wi-Fi who have Add Friends open | Done |

### Accounts (5.1.1(v), 4.8)

| They look for | How Plain meets it | Status |
|---|---|---|
| Account deletion in the app, easy to find, not via email or a website | Messages > your picture > Delete Account (last row). It may ask for a fresh sign-in: for the demo account, the same code | Done |
| Deletion removes the account's data, including content shared with others | The account, its devices, queues, attachments and the history log go; its Site Comments and likes go too (`comments.DeleteAccountTx`); only what a report holds is kept, 90 days (privacy policy) | Done |
| Sign in with Apple tokens revoked on deletion | `auth/revocation.go` calls Apple's `/auth/revoke` | Done |
| Sign in with Apple server notifications | Endpoint built. The URL must be set on the production App ID | **Owner** (readiness to-do 7) |
| 4.8: a privacy-preserving login beside any third-party login | Plain has no third-party login: its own email sign-in plus Sign in with Apple | Done |
| The app usable without an account where it can be | Browsing needs none. The intro's Messages step has Not Now | Done |

### Privacy (5.1.1, 5.1.2)

| They look for | How Plain meets it | Status |
|---|---|---|
| The App Privacy label matches what the app does | The table in `docs/app-store-submission.md`, owner item 3. Published 2026-12-08; one open point since: a summary report carries a page address or a search, with no account (item 3, "Reporting a summary") | **Owner** (web UI only) |
| Privacy manifests for the app and each extension | All four targets, with required reasons | Done |
| Purpose strings that name the feature (5.1.1(ii)) | Camera (sites, Messages photos and videos, profile and group photos, the code scanner, AutoFill's card scan), mic, speech, location (sites only), local network (pages and People Nearby, `_plain-nearby._tcp` in `NSBonjourServices`), Face ID (private tabs, hidden messages, saved cards), Photo Library Add. No calendar or contacts string: those files open the system's sheets, which need no access | Done |
| Privacy policy URL that works, and reachable in the app | `https://plainbrowser.com/privacy` answers 200; Settings > About > Privacy Policy; the sign-in form links it | Done |
| Denying a permission leaves the app usable | Every permission is asked only when needed (a site, the code scanner, dictation, People Nearby). Denied, that one action is unavailable and the rest works | Done |

### Other

| They look for | How Plain meets it | Status |
|---|---|---|
| Export compliance | `ITSAppUsesNonExemptEncryption = NO`: CryptoKit, Security and URLSession only, standard algorithms, no crypto library of Plain's own. The Messages protocol is Plain's design over those primitives, not a proprietary algorithm | Done; **Watch** (Gap 6) |
| Age rating, including the new questions (due 2027-01-12) | Answered: 16+ for Unrestricted Web Access. Shared Location: No (People Nearby shares a sealed card on the local network, never a location) | Done |
| 4.5.4 push: never required, never marketing | Asked after sign-up. Pushes carry only ciphertext | Done |
| 2.3 accurate metadata | Screenshots from the real app. No other platforms named (2.3.10). The app itself never sends an App Store install to TestFlight ("Update Plain", fixed 2026-12-09) | Done |
| 3.1 payments | None | Done |
| 2.5.4 background modes used only for their purpose | `audio`: a page's sound (a video pauses on leaving the app unless it is in picture in picture or on AirPlay, as in Safari) and Listen to Page (the system's voice reading an article, with Now Playing), both started by the user and audible. `remote-notification` and `fetch`: iCloud sync and Messages' prekeys. No silent audio keeps the app alive | Done |
| 2.5.5 works on an IPv6-only network (App Review's NAT64) | The app reaches its server and sites by host name through URLSession and WebKit. No IP address literals in the app's code | Done |
| Built with a current Xcode (26 or later since 2026-04-28) | Xcode 26.6 on the build Macs | Done |

## Notifications: what App Review sees

**What 1.0 ships, without the filtering entitlement** (owner, 2026-12-09; the review notes'
NOTIFICATIONS block says the same):
- A message from Plain Team arrives as a normal notification. The extension decrypts it on the
  phone and shows the sender and text.
- Without the entitlement, the extension must show every push it gets.
- So a notification already on screen stays there. Unsending doesn't remove it, editing doesn't
  change it, and muting doesn't hide what already arrived. Reading on one device doesn't clear
  the others until Plain opens there.
- Plain Team never unsends or edits, so a reviewer only sees this if they test unsend or edit
  across two devices.

**With the entitlement** (`com.apple.developer.usernotifications.filtering`, request N86APMPNY9):
- The extension can return empty content.
- An unsend removes the earlier notification, and an edit or reaction to a shown message adds
  none.
- A blocked sender's or a muted chat's pushes are dropped.
- Reading on one device clears the notifications on the others.
- Not in 1.0. It was the owner's blocker for 1.0 until 2026-12-09; now it goes into the first
  update after Apple grants it, with the checklist in `docs/research/messages-notifications.md`
  §13.

## Countdowns on the Lock Screen (tier B): why it is not spam (4.5.3)

Guideline 4.5.3: "Do not use Apple Services to spam, phish, or send unsolicited messages to
customers, including ... Push Notifications, Live Activities". A countdown ("on in 20 minutes")
started by a friend shows as a Live Activity on the recipients' Lock Screens, started by Plain's
server with push-to-start (plan `docs/research/chat-timer-plan.md` §5.3). It is always on. For the
review notes:

- **Only from people you accepted, in chats you did not mute.** The server starts a card only on
  devices the message itself was sent to, of members who accepted the chat (never a request from
  someone they have not accepted), who did not mute it, and with no block either way. Never the
  sender's own devices, never someone who joined after.
- **One alert, not two.** The card's start is the only alert: the message's own notification on
  those phones arrives passive (list only, no sound), as the HIG asks ("don't use push
  notifications alongside Live Activities for the same updates"). No sound is requested on the
  start; +5, cancel, zero and the end carry no alert at all.
- **Hard quotas on the server**, whatever a modified app sends: one running countdown per chat
  (a sender's new one replaces their own), 2 running at once per sender, at most 6 starts an hour
  on any one phone, durations 1 minute to 4 hours, 3 extensions of 5 minutes. Every card ends 15 minutes
  after zero, or at once when the sender cancels or unsends; all are gone within 8 hours.
- **The person stays in control.** Every card has Can't, which ends it on that phone; the chat
  can be muted (no further cards) and the sender blocked or reported, as for any message. iOS
  itself asks "Allow Live Activities from Plain?" under the first card, and Plain never adds words
  to that prompt or asks again; Don't Allow, or Live Activities off in Settings, stops every card
  (the app then tells the server to forget its token).
- **Content-free pushes.** The pushes carry only a random-looking key and the end time; the words
  and the sender's name are filled in on the phone from the encrypted message. No ads, no
  promotions, nothing Plain itself sends.
- **For the reviewer:** a countdown from Plain Team shows the card on the review phone; it needs
  the Broadcast capability on the App ID (a lead step).

## The review accounts

| Account | Handle | Who signs in | Credentials |
|---|---|---|---|
| Reviewer | `@plain.review` | App Review, on their phone | Keychain `plain-review-account`: the address is the account, the code is the password |
| Plain Team | `@plain.team` | The bot, `tools/plain-friends -review`, a LaunchAgent on test Mac 2 | Keychain `plain-review-team` |

How it works:

1. `plain-server review setup` makes both accounts on the server, with their reserved handles and
   `accepted` both ways. Only these two `email_identities` rows are marked `review`, the only rows
   a review code signs in to.
2. The reviewer signs in with Continue with Email, the address and the code. No email is sent.
   Their phone publishes the account's first keys, as any new account does.
3. Within about 15 seconds the bot sees the keys and opens the DM. It says one hello line, with
   its profile name "Plain Team": "Hi, this is Plain Team, an automatic account for trying
   Messages. Send anything: text, a photo, a link." The reviewer sees a normal conversation, not a
   request.
4. The bot answers only `@plain.review`, with a read receipt, typing and one short line that fits
   the kind of message (no AI, no random words; the table is `reviewWords` in
   `tools/plain-friends/reviewreplies.go`):
   - text: "Got your message." and the next tip, in a fixed order that repeats: send a photo; send
     a link to see its card; touch and hold a message to react or reply; try an edit or an
     unsend;
   - a photo or video: "Got your photo or video."; a file: "Got your file.";
   - a link in a text: "Got the link."; a link card: "Got the link. Its card shows on both sides.";
   - a text that replies to a message: "Got your reply.", sent as a reply to it;
   - the first reaction to one of its messages in a chat: it reacts back once to the
     reviewer's last message; later reactions get nothing;
   - a text edit: "Saw your edit."; an unsend: "Saw that you unsent a message.";
   - any other message kind: "Got it.".

   It sends no card, edit, unsend or group of its own. It never accepts a request and ignores
   everyone else.
5. Once, the bot posts two comments and one reply on plainbrowser.com's Site Comments. They have
   no links, because a new account can't post links for 7 days. A tap on "@plain.team" there opens
   Plain Team's person card; they are friends, so its button is Message, which opens the chat (the
   notes' SITE COMMENTS step). A commenter the reviewer doesn't know shows Add.
6. If the reviewer deletes the account: `scripts/review-account.sh reset` (only if it still
   exists), then `review setup`. That gives a fresh, key-less account with the same handle and
   the same code. Run both before every submission, so a new reviewer never meets an old
   reviewer's key.

### Steps for the lead (in order)

**Checks before submitting (read-only):** steps 1 to 4 are done when production runs the
current server with the four `PLAIN_REVIEW_*` variables; `./plain-server review status` shows
`@plain.review` and `@plain.team`, friends, with keys published; the bot's LaunchAgent on the
test Mac is running; sign-ups are open and under the `max_accounts` cap, the away
switch is not set, comments mode is `on`, and plainbrowser.com's thread has Plain Team's comments. Run the
reset and `review setup` of step 5 last, after the 1.0 build is attached and nobody will sign in
to the reviewer account again; then step 6. Also confirm a moderator exists
(`docs/app-store-submission.md`, item 8); if none does, no report pushes anyone. `railway ssh` needs `./plain-server`, not
`plain-server` (the binary is not on the container's PATH).

The codes are already generated: `scripts/review-account.sh generate` stored
`plain-review-account` and `plain-review-team` in this Mac's login Keychain on 2026-12-07.

1. **Deploy the server** from this branch to production, after review and merge (migration 0024
   is additive). Check `/readyz` answers 200.
2. **Set the variables without a deploy**, only once step 1's build is live everywhere. No old
   build may ever see a fixed code: it would skip the review checks. In a directory linked to `plainbrowser-prod`
   (`railway link`), run `scripts/review-account.sh railway`. It sets `PLAIN_REVIEW_EMAIL`,
   `PLAIN_REVIEW_CODE`, `PLAIN_REVIEW_TEAM_EMAIL` and `PLAIN_REVIEW_TEAM_CODE` from stdin, with
   `--skip-deploys`. Then redeploy once, so the running service reads them.
   `railway ssh -- ./plain-server check-config` must pass.
3. **Create both accounts and make them friends:** `railway ssh -- ./plain-server review setup`.
   It prints `@plain.team … created`, `@plain.review … created`, `friends yes`.
4. **Start Plain Team on test Mac 2** (`<mac2>` below is its ssh host name: `mac2` in
   `PLAIN_BUILD_HOSTS`, in the gitignored `scripts/local.env`):
   - Build: `(cd tools/plain-friends && GOOS=darwin GOARCH=arm64 go build -o /tmp/plain-friends .)`
   - Copy the build to test Mac 2: `scp /tmp/plain-friends <mac2>:/tmp/`
   - Copy the bot's code to test Mac 2: `scripts/review-account.sh bot-keychain mac2`
   - Install it: `ssh <mac2> 'sh -s -- --review install /tmp/plain-friends' < tools/plain-friends/launchagent.sh`
   - Remove the copied binary: `ssh <mac2> rm /tmp/plain-friends`; also delete the local
     `/tmp/plain-friends`.
   - `ssh <mac2> 'sh -s -- --review logs' < tools/plain-friends/launchagent.sh` must show
     "ready as @plain.team", "event stream connected" and "seeded 3 comments on
     plainbrowser.com".
   - `scripts/review-bot-status.sh` must end with `OK` (see "Keeping Plain Team up").
5. **Check from a phone:**
   - Sign in to the reviewer account with the code.
   - The hello must arrive and a reply must come.
   - plainbrowser.com's Site Comments must show Plain Team's comments.
   - Then run `scripts/review-account.sh reset` and `railway ssh -- ./plain-server review setup`,
     so the reviewer starts with no keys.
6. **App Store Connect > App Review Information:**
   - Sign-in required: Yes.
   - User Name: `scripts/review-account.sh address`.
   - Password: `scripts/review-account.sh code` copies it to the clipboard.
   - Notes: from `docs/app-store-submission.md`, with the code pasted on its "Sign-in code" line
     (Apple asks for authentication codes in the notes).
7. **During review:**
   - Keep the bot running: `scripts/review-bot-status.sh` must say `OK` (see "Keeping Plain Team
     up"). `plain-server review status` shows both accounts.
   - The logs show `kind: review_sign_in` lines: each sign-in, wrong code and lockout.
   - A lockout ("review sign-in locked for the day") means someone guessed codes. Run
     `scripts/review-account.sh rotate` (new codes, same addresses), then step 2,
     `bot-keychain mac2`, `launchagent.sh --review install` again (it restarts), and
     `railway ssh -- ./plain-server review unlock`. Update the Password and the notes' code in
     App Store Connect.
8. **After approval:** leave everything in place for the next version's review. To turn the
   review sign-in off, delete the four variables and stop the bot
   (`launchagent.sh --review uninstall`).

### Keeping Plain Team up

App Review depends on Plain Team: a reviewer who writes and gets no answer sees a broken feature.
The bot must run for the whole review, and test Mac 2 must never sleep (`sudo pmset -a sleep 0`;
a sleeping Mac drops the bot off the network).

**How it gets messages.** Like the app: on start it reads the queue to its end, then holds one
event stream (`GET /v1/events`, `docs/messages-api.md` §6) and handles each message as it arrives.
It reconnects with the documented backoff (0.5 s up to 30 s, ±20 %) and at once after the
server's 14-minute rollover. It reads the queue again only after a `resync`, and once every 5
minutes while no stream can be opened. Requests per hour, idle: about 4 stream connects and 30
handle lookups; while `@plain.review` has no keys yet, also 240 key checks (one every 15 s, so
the hello comes within 15 s of the reviewer's sign-in). Each message adds one acknowledgement.
Before 2026-12-09 it polled the queue every 1.5 s: about 2,300 requests an hour.

**Check it** from this Mac: `scripts/review-bot-status.sh` (default host `mac2`). It prints:

- `agent: loaded`: the LaunchAgent `com.plainbrowser.plain-review-friend` is loaded;
- `process: alive, pid …`;
- `heartbeat: fresh, … s old`: the bot rewrites
  `~/Library/Application Support/plain-review-friend/team.heartbeat.json` every minute. The file
  shows the state (`connected`, `connecting`, `reconnecting`, `catching up`, `fallback poll`,
  `signing in`), when the stream connected, when the last message came, the last error and the
  requests in the last hour. It holds no message, key, code or token;
- `sleep: never`;
- then `OK` (exit 0), or `NOT OK` (exit 1) with the line that failed.

**Roll out a new build of the bot** (the old binary stays as `.prev`; `<mac2>` as in step 4):

1. Build: `(cd tools/plain-friends && GOOS=darwin GOARCH=arm64 go build -o /tmp/plain-friends .)`
2. Copy: `scp /tmp/plain-friends <mac2>:/tmp/`
3. Keep the old binary:
   `ssh <mac2> 'cp ~/.local/bin/plain-review-friend ~/.local/bin/plain-review-friend.prev'`
4. Install (this restarts the agent; the state is kept, so nothing is greeted twice):
   `ssh <mac2> 'sh -s -- --review install /tmp/plain-friends' < tools/plain-friends/launchagent.sh`
5. Health: `scripts/review-bot-status.sh` must end with `OK`; `ssh <mac2> 'sh -s -- --review logs 50'
   < tools/plain-friends/launchagent.sh` must show "ready as @plain.team" and "event stream connected".
6. Remove the copies: `ssh <mac2> rm /tmp/plain-friends`, and the local `/tmp/plain-friends`.
7. **Roll back** if step 5 fails: run
   `ssh <mac2> 'sh -s -- --review install ~/.local/bin/plain-review-friend.prev' < tools/plain-friends/launchagent.sh`
   and check step 5 again. Once the new build has run well, remove the `.prev` file.

**Restart it:** `ssh <mac2> 'sh -s -- --review restart' < tools/plain-friends/launchagent.sh`,
or install again (step 4), which also restarts it. Logs: `ssh <mac2> 'sh -s -- --review logs 100'
< tools/plain-friends/launchagent.sh`.

**What the failures mean:**

- `process: NOT running` and the heartbeat's state `stopped: replaced by another instance`:
  another copy of the bot opened the stream with the same state (a manual run, or the state
  copied to another Mac). The LaunchAgent restarts the bot only after a failure, so the two never
  take turns. Stop the other copy, then restart this one.
- State `signing in` with an error: the session ended. The bot signs in again by itself, as a new
  device, waiting up to 5 minutes between tries. A wrong code (after `rotate`) needs
  `bot-keychain mac2` and a restart.
- State `reconnecting` or `fallback poll` for more than a few minutes: the server's stream is
  down; messages still arrive, up to 5 minutes late. Check `/readyz` and the server logs.
- `heartbeat: STALE` with the process alive: the bot is stuck. Restart it.
- The agent line says it started many times, and the logs show `FATAL: cannot save the state`:
  the disk can't be written. The bot stops rather than run ahead of its saved state (which
  could answer a message twice), after sending the replies already due, and the LaunchAgent
  starts it again every 30 s. Free the disk.
- After a **server database restore**, the bot's queue position can be above the server's
  queue: the state says `halted: restore, run new-device` and the last error `ack_ahead`. It
  stops reading and acknowledging (an acknowledgement could delete renumbered messages unread),
  and the halt is saved: each restart exits at once without a request, and `health` says NOT
  OK, until you run new-device. Move it to a new device (keys kept, a new queue from row 1):
  `ssh <mac2> 'sh -s -- --review new-device' < tools/plain-friends/launchagent.sh`.

### Testing the review accounts

- **Server flow tests:** `server/scripts/test.sh -run TestReview ./internal/flowtest/`. They
  cover:
  - the code works for its address only, typed in any case;
  - the other review code, other addresses and near addresses are refused;
  - no email is sent and no account is ever created;
  - a person's account at that address is never taken over or adopted;
  - Delete Account by reauth with the code;
  - recreating after deletion;
  - the shared 10-a-day budget of wrong codes across sources, and its lockout log;
  - concurrent wrong codes can't pass the budget together; `review unlock` clears it;
  - a code stored while the address was marked doesn't sign in once it isn't;
  - the address's start limits;
  - no email budget is spent;
  - no code or address in the logs.

  Config: `go test ./internal/config -run TestReviewSignIns`.
- **End to end against a local server** (Postgres, `plain-server` with `PLAIN_ENV=dev` and the
  four variables, then `plain-server review setup`): `tools/plain-friends`
  `TestReviewE2E` with `PLAIN_FRIENDS_REVIEW_E2E=<url>`. It checks:
  - the reviewer signs in, publishes keys and gets the hello;
  - the DM's state is `accepted`;
  - its own message gets a receipt and the first tip as a reply (the answer to a text);
  - a stranger gets nothing;
  - the comments are seeded.

  On 2026-12-07 it passed with the Keychain's real codes, followed by
  `review-account.sh reset` against the same server and `review setup`. The codes and addresses
  were absent from the server log.

## Gaps (still missing for approval)

1. **The notification filtering entitlement** (N86APMPNY9): not a gap for 1.0 any more (owner,
   2026-12-09). 1.0 ships without it; the notes describe what a reviewer sees. Recommendation:
   apply it the day it's granted (`docs/research/messages-notifications.md` §13) and ship it as
   the first update.
2. **Production must run the server**: the review sign-in, the word filter and `/terms` live.
   The lead's remaining steps: the reset and `review setup` (step 5) right before submitting,
   and step 6.
3. **The sign-in video: recorded, not attached.** One 2026 report shows a fixed code can still be
   misread as "can't receive the code". The demo is
   `~/plainbrowser/build/review-video/plain-review-demo-v3.mp4` on the owner's Mac (gitignored, so
   it stays outside the repo): 103 seconds, recorded on 2026-12-08 from a Release simulator build
   of `dev` (5cb720ce) against the dev server, with its own throwaway review accounts
   (`plain-server review setup` on dev, Plain Team's bot in `-review` mode), deleted afterwards. It
   shows the bar's Messages button, Continue with Email, the code step, Plain Team's hello and
   reply, a YouTube post in Post View sent to Plain Team with Send in Plain as a link card, Site
   Comments on plainbrowser.com, and Settings > AutoFill. The address and code are blurred. It
   replaces the earlier recordings (v1, 72 s; v2, 102 s, lost). The production review account was
   not used, so it needs no reset. The UI test that drove it and its recording script are kept
   beside it, in `driver/`, for a re-recording. Recommendation: the lead attaches it in App Review
   Information (App Store Connect, or the API's `appStoreReviewAttachments`).
4. **Someone must answer reports within 24 hours, during review and after.** Report pushes
   reach the accounts in `moderators`; the lead checks production has one and adds the
   owner's account if not (`./plain-server moderators add @<handle>`). Recommendation: the owner
   also checks `./plain-server reports list` every day.
   Each report gets a real decision from its content, including the reviewer's test reports.
5. **Owner web-UI items** from the submission doc: the App Privacy label, the DSA trader status,
   agreements, and the Sign in with Apple notification URL. Recommendation: do them in one
   sitting. Each takes minutes.
6. **Export compliance: watch.** Apple: OS-provided encryption "is exempt". Plain's E2EE protocol
   is its own construction over CryptoKit's standard primitives. That is not a proprietary
   algorithm, so `NO` stands. Recommendation: no change. If App Store Connect ever asks, answer
   "only encryption within Apple's operating system".
7. **People Nearby needs two phones.** A reviewer with one phone can't see it work.
   Recommendation: the notes say so. Optionally, show it in the video from Gap 3 with a second
   phone.
8. **The code-screen wording.** It says the code was emailed, which isn't true for the review
   address. Recommendation: the notes and the Password field cover it. If the owner wants it
   tighter, a neutral line for everyone ("Enter the 6-digit code.") would do it, never a special
   case for one address.
9. **A second reviewer on another Apple Account.** The first reviewer's phone made the account's
   Messages key, which sits in their iCloud Keychain. A second reviewer's phone waits 10 seconds,
   then shows "Looking for your messages" with Start Fresh, which replaces the key (protocol §6;
   docs/research/new-device-keys.md). The notes tell them to tap it: "If Messages says 'Looking
   for your messages', tap Start Fresh." A review account never sees Use Another Device (the
   server answers `can_join` "none" for it, wire §4D), and its Start Freshes are not limited
   per day and send no email. Plain Team takes the review account's new key by itself
   and says hello again under each new key (`tools/plain-friends`, `reviewTick`). Not tested end
   to end: that hello after a key change on the dev server (`PLAIN_FRIENDS_REVIEW_E2E`). Recommendations: run the reset before each submission; test a key replacement
   against the bot on the dev server once; if a rejection names it, add a second review account.

## Sources

Read 2026-12-07. Items marked *anecdotal* are developer reports, not Apple rules.

**Apple's rules and help pages:**
- App Review Guidelines, last updated 2026-10-16 (1.2, 2.1(a), 2.3.1(a), 2.5.6, 2.5.19, 4.8,
  5.1.1): https://developer.apple.com/app-store/review/guidelines/ and the change note
  https://developer.apple.com/news/?id=92th7e5i
- App Review Information fields (the demo account "must not expire"; extra accounts in Notes):
  https://developer.apple.com/help/app-store-connect/reference/app-review-information
- Authentication codes belong in the Notes, "without it, a call may be required":
  https://developer.apple.com/help/app-review/before-submitting-for-review/complete-review
- App Review timing and demo videos: https://developer.apple.com/distribute/app-review/
- Expedited review:
  https://developer.apple.com/help/app-review/after-submitting-for-review/request-expedited-review
- Preparing your app to be the default web browser:
  https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser
- Offering account deletion in your app:
  https://developer.apple.com/support/offering-account-deletion-in-your-app/
- Revoking Sign in with Apple tokens:
  https://developer.apple.com/documentation/signinwithapplerestapi/revoke-tokens
- Complying with encryption export regulations:
  https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations
- App privacy details: https://developer.apple.com/app-store/app-privacy-details/
- Privacy manifest files:
  https://developer.apple.com/documentation/bundleresources/privacy-manifest-files
- Purpose strings, 5.1.1:
  https://developer.apple.com/help/app-review/guideline-reference/5-1-1-purpose-strings

**Apple news:**
- New age rating questions, due 2027-01-12: https://developer.apple.com/news/?id=yxkh08us
- iPhone Duo screenshots: https://developer.apple.com/news/?id=kkphp5qo
- Upcoming requirements (Xcode 26): https://developer.apple.com/support/upcoming-requirements/

**Developer reports and vendor guides:**
- *Anecdotal:* a 2.1(a) rejection, "unable to receive verification code by email":
  https://developer.apple.com/forums/thread/849775
- *Anecdotal:* a 1.2 rejection asking for an EULA, 24-hour action and immediate removal:
  https://developer.apple.com/forums/thread/807358
- *Anecdotal:* review queues in 2026: https://developer.apple.com/forums/thread/852627
- Vendor guides to fixed-code demo users for App Review:
  https://clerk.com/docs/ios/guides/development/deployment/app-review.md and
  https://docs.authgear.com/strategies/passwordless-demo-user-for-apple-app-review
