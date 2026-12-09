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
2. **Operations.** Production must have a moderator, so a report pushes someone, and reports
   need an answer within 24 hours, during review and after. Production's current state and the
   operator's steps: the operator runbook (private operator repository).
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
9. **Queue time.** Apple says 90 % of submissions are reviewed within 48 hours. Developers
   reported 10 to 15 day queues in October 2026. Plan for a week.

## Checklist

Status words:
- **Done:** true in the code or the listing.
- **Lead:** a step in the operator runbook (private operator repository).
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
| "A method for filtering objectionable material" | Comments: a word filter (production's list is private configuration; the public default is a subset of LDNOOBW), a limit on refused posts, a link filter, duplicate and rate limits. Messages are end-to-end encrypted, so the server can't scan them. Instead: a stranger's request carries one text until accepted, three declined requests stop that person, and there are send limits | Comments: Done (the filter deploys with the server). Messages: **Watch**, no rule exempts encrypted chat |
| Report, with "timely responses" | Message: touch and hold, Report…. Chat: list row menu or the chat's info. Requests: •••. Comment: menu, Report. A group's photo and name are set by its members and are end-to-end encrypted like messages: Report on the chat reports the group and the chosen messages (a report carries no profile or group photo; say so if asked). A push reaches the owner for each report; with `PLAIN_REPORT_ALERT_EMAIL` set, an email alert (bursts coalesced) and a daily digest of open reports, with a LATE line at 20 hours (`docs/messages-moderation.md` §6.1a). `plain-server reports summary` and the moderation terminal app show every open report and its age. In Site Comments, reports from 3 established accounts hide the comment at once until a person restores or removes it (§5.5) | Done (email: once the address is set) |
| Acting within 24 hours, removing the content and ejecting the user (reviewers' wording; Apple's rule says "timely") | Terms: "Plain reads every report and acts within 24 hours: it removes content that breaks these rules and ends the accounts of people who post it." `comments remove` and `ban` cover all 11 rules of the terms. Nothing bans by itself | **Owner**: during review and for as long as Plain ships |
| Block abusive users, and their content leaves at once | Chat menu, Block. Requests' •••. Comment menu, "Block @user" (their comments leave the view). A block stops content both ways at the server | Done |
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

## The review accounts

App Review signs in to `@plain.review` with Continue with Email and a fixed code; a second
account, `@plain.team` (Plain Team), answers it, so the reviewer sees a real end-to-end encrypted
conversation. The server side is public, so anyone can check it:

1. `plain-server review setup` makes both accounts on the server, with their reserved handles and
   `accepted` both ways. Only these two `email_identities` rows are marked `review`, the only rows
   a review code signs in to.
2. The reviewer signs in with Continue with Email, the address and the code. No email is sent.
   Their phone publishes the account's first keys, as any new account does.

Plain Team's bot, its scripts and the operator's steps (deploying the variables, the codes in
the Keychain, rotation and lockout, keeping the bot up, the reset before each submission) live in
the private operator repository, not here (decisions 2026-12-09, "The review bot and the
operator runbook are private").

### Testing the review sign-in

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
- **End to end with the bot:** the operator repository's `scripts/test.sh` (a local server with
  made-up codes).

## Gaps (still missing for approval)

1. **The notification filtering entitlement** (N86APMPNY9): not a gap for 1.0 any more (owner,
   2026-12-09). 1.0 ships without it; the notes describe what a reviewer sees. Recommendation:
   apply it the day it's granted (`docs/research/messages-notifications.md` §13) and ship it as
   the first update.
2. **Production runs the server (closed 2026-12-09)**: the review sign-in, the word filter and
   `/terms` are live. What is left is the operator's: the reviewer's reset and `review setup`
   right before submitting, and App Review Information (operator runbook).
3. **The sign-in video: recorded, not attached.** One 2026 report shows a fixed code can still be
   misread as "can't receive the code". The demo is
   `~/plainbrowser/build/review-video/plain-review-demo-v3.mp4` on the owner's Mac (gitignored, so
   it stays outside the repo): 103 seconds, recorded on 2026-12-08 from a Release simulator build
   of `dev` (5cb720ce) against the dev server, with its own throwaway review accounts
   (`plain-server review setup` on dev, Plain Team's bot), deleted afterwards. It
   shows the bar's Messages button, Continue with Email, the code step, Plain Team's hello and
   reply, a YouTube post in Post View sent to Plain Team with Send in Plain as a link card, Site
   Comments on plainbrowser.com, and Settings > AutoFill. The address and code are blurred. It
   replaces the earlier recordings (v1, 72 s; v2, 102 s, lost). The production review account was
   not used, so it needs no reset. The UI test that drove it and its recording script are kept
   beside it, in `driver/`, for a re-recording. Recommendation: the lead attaches it in App Review
   Information (App Store Connect, or the API's `appStoreReviewAttachments`).
4. **Someone must answer reports within 24 hours, during review and after.** Report pushes
   reach the accounts in `moderators`, so the owner's account must be one (operator runbook).
   Recommendation: the owner also reads the open reports every day.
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
   Messages key, which sits in their iCloud Keychain. A second reviewer's phone waits 60 seconds,
   then asks "Your Messages key hasn't arrived…" with Set Up on This iPhone, which replaces the
   key (protocol §6). The notes tell them to tap it. Not tested: Plain Team answering after
   the key change (the bot accepts an unverified friend's new key, as the app does, but no test
   covers it). Recommendations: run the reset before each submission; test a key replacement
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
