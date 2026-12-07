# App Review guide

This is what App Review checks in an app like Plain, and how Plain meets each check. Written
2026-12-07 for the 1.0 submission. Nothing was submitted.

- The listing and its fields: `docs/app-store-submission.md`.
- The privacy and entitlement audit: `docs/app-store-readiness.md`.
- The review accounts' design: decisions, "App Review: the review accounts".

**Bottom line.** Plain covers every check below in code. Approval now depends on two things:

1. **Operations.** The production server runs this branch with the review variables. Someone
   answers reports within 24 hours.
2. **The demo sign-in.** The reviewer types a fixed code, and no email arrives. Some reviewers
   reject apps that use code sign-in even when the notes explain it (risk 1).

## Top risks, in order

1. **2.1(a), the reviewer can't sign in.** One 2026 report: an app was rejected as "unable to
   receive verification code by email" even though its notes gave a fixed code. Plain's answer:
   - the code goes in the Password field, not only in the notes;
   - the notes' first lines say no email arrives;
   - a 30-second screen recording of the sign-in is attached (Gap 3).
2. **1.2, user-generated content.** Messages and Site Comments are user-generated content.
   Reviewers want four things: a filter, Report with a 24-hour response, Block, and terms with
   zero-tolerance wording. Plain has all four. The 24-hour promise is a human duty during review.
   One 2025 rejection also asked for immediate removal from the feed. Plain does that: blocking
   someone hides their comments at once.
3. **The backend is off or closed during review.** 2.1(a) says "turn on your back-end service!"
   Production needs this branch deployed, sign-ups open and under `max_accounts`, the away switch
   off, and the review variables set.
4. **Notifications look stale.** The notification filtering entitlement (N86APMPNY9) is not
   granted yet, so an unsent or edited message stays in Notification Center. The owner made this a
   blocker for the 1.0 release ("Notifications", below).
5. **The privacy label doesn't match the app** (5.1.1, 5.1.2). The table in the submission doc
   matches the code and `PrivacyInfo.xcprivacy`. It is published by hand in the web UI, and a
   missed tick shows up as a mismatch.
6. **Queue time.** Apple says 90 % of submissions are reviewed within 48 hours. Developers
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
| Every feature reachable, nothing hidden (2.5.19) | The notes give the path to each feature. People Nearby needs two phones on one Wi-Fi network; the notes say so and name the other two ways to add someone | Done |
| Specific notes for new features (2.3.1(a): "generic descriptions will be rejected") | Notes in `docs/app-store-submission.md`, one block per feature | Done |
| A demo video for setups that are hard to reproduce | Recommended for the sign-in (Gap 3) | Gap |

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
| "A method for filtering objectionable material" | Comments: a word filter (249 terms, LDNOOBW, trimmed), a link filter, duplicate and rate limits. Messages are end-to-end encrypted, so the server can't scan them. Instead: a stranger's request carries one text until accepted, three declined requests stop that person, and there are send limits | Done (filter deploys with the server) |
| Report, with "timely responses" | Message: touch and hold, Report…. Chat: list row menu or the chat's info. Requests: •••. Comment: menu, Report. A push reaches the owner for each report | Done |
| Acting within 24 hours, removing the content and ejecting the user | Terms: "Plain reads every report and acts within 24 hours: it removes content that breaks these rules and ends the accounts of people who post it." | **Owner**: keep it during review |
| Block abusive users, and their content leaves at once | Chat menu, Block. Requests' •••. Comment menu, "Block @user" (their comments leave the view). A block stops content both ways at the server | Done |
| Published contact information | `/support` (also the App Store Support URL), About > Support, the ban notice | Done |
| Terms with "no tolerance for objectionable content or abusive users", agreed before posting | `docs/terms.md` §"Plain does not tolerate objectionable content or abusive users". The sign-in form links it: "By continuing, you agree…" | Done |
| No random or anonymous chat ("Chatroulette-style") | Signed-in, persistent usernames. No directory or matching. People Nearby shows only people on the same Wi-Fi who have Add Friends open | Done |

### Accounts (5.1.1(v), 4.8)

| They look for | How Plain meets it | Status |
|---|---|---|
| Account deletion in the app, easy to find, not via email or a website | Messages > your picture > Delete Account (last row). It asks for a fresh sign-in: for the demo account, the same code | Done |
| Sign in with Apple tokens revoked on deletion | `auth/revocation.go` calls Apple's `/auth/revoke` | Done |
| Sign in with Apple server notifications | Endpoint built. The URL must be set on the production App ID | **Owner** (readiness to-do 7) |
| 4.8: a privacy-preserving login beside any third-party login | Plain has no third-party login: its own email sign-in plus Sign in with Apple | Done |
| The app usable without an account where it can be | Browsing needs none. The intro's Messages step has Not Now | Done |

### Privacy (5.1.1, 5.1.2)

| They look for | How Plain meets it | Status |
|---|---|---|
| The App Privacy label matches what the app does | The table in `docs/app-store-submission.md`, owner item 3 | **Owner** (web UI only) |
| Privacy manifests for the app and each extension | All four targets, with required reasons | Done |
| Purpose strings that name the feature (5.1.1(ii)) | Camera, mic, speech, location (sites only), local network (pages and People Nearby, `_plain-nearby._tcp` in `NSBonjourServices`), Face ID, Photo Library Add | Done |
| Privacy policy URL that works | `https://plainbrowser.com/privacy` answers 200 | Done |

### Other

| They look for | How Plain meets it | Status |
|---|---|---|
| Export compliance | `ITSAppUsesNonExemptEncryption = NO`: CryptoKit, Security and URLSession only, standard algorithms, no crypto library of Plain's own. The Messages protocol is Plain's design over those primitives, not a proprietary algorithm | Done; **Watch** (Gap 6) |
| Age rating, including the new questions (due 2027-01-12) | Answered: 16+ for Unrestricted Web Access. Shared Location: No (People Nearby shares a sealed card on the local network, never a location) | Done |
| 4.5.4 push: never required, never marketing | Asked after sign-up. Pushes carry only ciphertext | Done |
| 2.3 accurate metadata | Screenshots from the real app. No other platforms named (2.3.10) | Done |
| 3.1 payments | None | Done |
| Built with a current Xcode (26 or later since 2026-04-28) | Xcode 26.6 on the build Macs | Done |

## Notifications: what App Review sees

**Today, without the filtering entitlement:**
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
- The owner made the grant a blocker for the 1.0 release. Apply it with
  `docs/messages-followups.md` §1 before the 1.0 build.

## The review accounts

| Account | Handle | Who signs in | Credentials |
|---|---|---|---|
| Reviewer | `@plain.review` | App Review, on their phone | Keychain `plain-review-account`: the address is the account, the code is the password |
| Plain Team | `@plain.team` | The bot, `tools/plain-friends -review`, a LaunchAgent on macdesk | Keychain `plain-review-team` |

How it works:

1. `plain-server review setup` makes both accounts on the server, with their reserved handles and
   `accepted` both ways. Only these two `email_identities` rows are marked `review`, the only rows
   a review code signs in to.
2. The reviewer signs in with Continue with Email, the address and the code. No email is sent.
   Their phone publishes the account's first keys, as any new account does.
3. Within about 15 seconds the bot sees the keys and opens the DM. It says hello in two lines,
   with its profile name "Plain Team". The reviewer sees a normal conversation, not a request.
4. The bot answers only `@plain.review`: a read receipt, typing, a short true reply, sometimes a
   reaction. It never accepts a request and ignores everyone else.
5. Once, the bot posts two comments and one reply on plainbrowser.com's Site Comments. They have
   no links, because a new account can't post links for 7 days.
6. If the reviewer deletes the account: `scripts/review-account.sh reset` (only if it still
   exists), then `review setup`. That gives a fresh, key-less account with the same handle and
   the same code. Run both before every submission, so a new reviewer never meets an old
   reviewer's key.

### Steps for the lead (in order; none of them were run)

The codes are already generated: `scripts/review-account.sh generate` stored
`plain-review-account` and `plain-review-team` in this Mac's login Keychain on 2026-12-07.

1. **Deploy the server** from this branch to production, after review and merge (migration 0024
   is additive). Check `/readyz` answers 200.
2. **Set the variables without a deploy.** In a directory linked to `plainbrowser-prod`
   (`railway link`), run `scripts/review-account.sh railway`. It sets `PLAIN_REVIEW_EMAIL`,
   `PLAIN_REVIEW_CODE`, `PLAIN_REVIEW_TEAM_EMAIL` and `PLAIN_REVIEW_TEAM_CODE` from stdin, with
   `--skip-deploys`. Then redeploy once, so the running service reads them.
   `railway ssh -- plain-server check-config` must pass.
3. **Create both accounts and make them friends:** `railway ssh -- plain-server review setup`.
   It prints `@plain.team … created`, `@plain.review … created`, `friends yes`.
4. **Start Plain Team on macdesk:**
   - Build: `cd tools/plain-friends && GOOS=darwin GOARCH=arm64 go build -o /tmp/plain-friends .`
   - Copy the build to macdesk: `scp /tmp/plain-friends macdesk:/tmp/`
   - Copy the bot's code to macdesk: `scripts/review-account.sh bot-keychain macdesk`
   - Install it: `ssh macdesk 'sh -s -- --review install /tmp/plain-friends' < tools/plain-friends/launchagent.sh`
   - Remove the copied binary: `ssh macdesk rm /tmp/plain-friends`; also delete the local
     `/tmp/plain-friends`.
   - `ssh macdesk 'sh -s -- --review logs' < tools/plain-friends/launchagent.sh` must show
     "ready as @plain.team" and "seeded 3 comments on plainbrowser.com".
5. **Check from a phone:**
   - Sign in to the reviewer account with the code.
   - The hello must arrive and a reply must come.
   - plainbrowser.com's Site Comments must show Plain Team's comments.
   - Then run `scripts/review-account.sh reset` and `railway ssh -- plain-server review setup`,
     so the reviewer starts with no keys.
6. **App Store Connect > App Review Information:**
   - Sign-in required: Yes.
   - User Name: `scripts/review-account.sh address`.
   - Password: `scripts/review-account.sh code` copies it to the clipboard.
   - Notes: from `docs/app-store-submission.md`.
7. **During review:**
   - Keep the bot running. `plain-server review status` shows both accounts.
   - The logs show `kind: review_sign_in` lines: each sign-in, wrong code and lockout.
   - A lockout ("review sign-in locked for the day") means someone guessed codes. Rotate with
     `generate --rotate`, then steps 2 and 6 again.
8. **After approval:** leave everything in place for the next version's review. To turn the
   review sign-in off, delete the four variables and stop the bot
   (`launchagent.sh --review uninstall`).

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
  - the address's start limits;
  - no email budget is spent;
  - no code or address in the logs.

  Config: `go test ./internal/config -run TestReviewSignIns`.
- **End to end against a local server** (Postgres, `plain-server` with `PLAIN_ENV=dev` and the
  four variables, then `plain-server review setup`): `tools/plain-friends`
  `TestReviewE2E` with `PLAIN_FRIENDS_REVIEW_E2E=<url>`. It checks:
  - the reviewer signs in, publishes keys and gets the hello;
  - the DM's state is `accepted`;
  - its own message gets a reply and a receipt;
  - a stranger gets nothing;
  - the comments are seeded.

  On 2026-12-07 it passed with the Keychain's real codes, followed by
  `review-account.sh reset` against the same server and `review setup`. The codes and addresses
  were absent from the server log.

## Gaps (still missing for approval)

1. **The notification filtering entitlement** (N86APMPNY9). The owner made it a blocker for the
   1.0 release. Recommendation: apply it the day it's granted (`docs/messages-followups.md` §1).
   Submit only after a build with it passes the device check.
2. **Production isn't running this branch.** The review sign-in, the word filter and `/terms`
   need it. Recommendation: the lead's steps 1 to 5, the day before submitting.
3. **No sign-in video.** One 2026 report shows a fixed code can still be misread as "can't
   receive the code". Recommendation: record a 30-second screen recording on a phone (the
   Messages button, Continue with Email, the address, the code, Plain Team's hello). Attach it in
   App Review Information.
4. **Someone must answer reports within 24 hours during review.** Report pushes reach the owner.
   Recommendation: the owner checks `plain-server reports list` daily while in review.
   Plain Team's comments can be reported by the reviewer. Close such a report as `no_action` with
   a note.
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
   address. Recommendation: no app change (a special case for one address would leak it into the
   UI). The notes and the Password field cover it.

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
