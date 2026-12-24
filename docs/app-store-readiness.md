# App Store readiness

An audit of `messages` (head `e9085a86`, 2026-12-06) against Apple's rules as published on that
day, so Plain, Messages included, can be submitted with no known rejection risk. Not release
prep: no screenshots, notes or App Store Connect changes were made. Items marked **Owner** are
things only the owner can do, mostly answers and URLs in App Store Connect.

Audited again on 2026-12-09 against `dev` (ec890a58) for the 1.0 submission: the rows changed that
day say so, and `docs/app-store-submission.md`, "Audit of 2026-12-09", lists every finding.

Audited again on 2026-12-20 against `dev` (319eb88ea) and production, against the guidelines last
updated 2026-10-16: see "Audit of 2026-12-20" below. It supersedes this file's older rows where
they disagree.

Status: **Done** (true in code, with a proof), **Fixed** (changed on `store-ready`), **Owner**
(needs the owner), **Blocker** (blocks a submission until done), **Watch** (fine today, could
break).

## Audit of 2026-12-20

**Not ready to submit.** Two high risks:

1. **5.1.2(i), Plain Team's AI.** **Fixed (2026-12-20, team-ai-consent; audit A1).** From
   2026-12-17 to 12-20 every Plain Team question went to Plain's AI with no permission asked. Now a
   person who never wrote to Plain Team sees the AI card at their first question: "Answer with
   Plain's AI?", what it reads, a Privacy Policy link, and Not Now / Allow. Nothing leaves for the AI
   before Allow, and Not Now gives automatic answers from the phone. The bot never implies a yes
   again (`ImplyConsent` only checks). By the owner's rule, accounts that had already written to
   Plain Team count as allowed (decisions, "Plain Team asks before its AI reads"). The reviewer's
   fresh account has no record, so the reviewer sees the card. Audit A8 (the device card doesn't
   say where details go) is covered: that card shows only after Allow, which says Plain's AI reads
   the chat.
2. **2.1(a) and 2.3.1, the review path and notes.** As audited: the notes said no personal data
   goes to any AI service and called Plain Team a test account, and the old review bot could not
   sign in as production's `@plain.team`. Since then (see "State at the end of 2026-12-20"): the
   notes are rewritten and owner-approved (A2), and the path is redesigned (B1). **Lead** still
   proves the reviewer's path on production.

Medium: handles skip the word filter (1.2); the help bot says "App Store or TestFlight". Low: help
text names Windows and Android; "Update Plain" can pick TestFlight on a review install; the
device-details card doesn't say where details go; screenshots are from 2026-12-09; leftover
`team_dms` row after deletion.

**State at the end of 2026-12-20 (the audit's lettered rows).** Only the rows below changed; the
rest are as the audit left them.
- **A2 (2.1(a), 2.3.1), review notes: Done, owner-approved 2026-12-20** (dev `89cce574c`). The
  notes now say Plain Team is Plain's help chat, answered by Plain's AI after the person taps Allow
  on a card ("Answer with Plain's AI?"), and automatically from the help pages after Not Now.
  The AI block says what goes to Plain's AI. The App Review guide's "The review accounts" and
  risk 9, and the submission doc, are rewritten to match. The notes still need pasting into App
  Store Connect with the sign-in code (the lead).
- **B1 (2.1(a)), the reviewer's path: designed, proof on production still open (Lead).** Plain
  Team (`@plain.team`) is the fresh reviewer's friend and says hello at the reviewer's first
  sign-in; `plain-server review status` prints a `greeting` line; a flow test proves a reset
  reviewer is greeted, can write, and that a block cancels the greeting (dev `04c6397a1`). Nothing
  of this has run on production yet: the server deploy, the reset and setup, and a real sign-in on
  the test iPhone are the lead's "Prove the reviewer path" in `docs/app-store-submission.md`.
- **B6 (2.3.10), the site's "Android · Coming soon" line: Done.** Removed and the site deployed on
  2026-12-20.

**Fixed in lane ugc-report-block (2026-12-20), merged to `dev` (`9c4639e12`); the server deploy is still the lead's:**
- **A3:** a group member's row in Info's member list has Report… and Block @handle in its hold
  menu, the DM's own items and strings. Report… sends their latest message in the group.
- **A4:** (client merged; the server deploy is open) someone else's row in the who-reacted card opens Report… and Block @handle on a tap. A
  reaction is reported by its own signed envelope, its emoji the content: the device keeps it 30
  days (migration `m28.reaction-evidence`). Reactions that arrived before the update have none:
  their Report… shows "No messages to report." and Block. **Lead** deploys the server: until then
  production prints a reported reaction as "Could not be verified".
- **A5:** a People Nearby row has a ••• with Report… and Block @handle. Report… sends the person's
  latest message in a conversation with them, if one exists; for a stranger with none it shows
  "No messages to report." and Block (reports cover messages only, moderation §14). **Lane
  report-gaps** (2026-12-20, not merged yet): Report… there sends the profile the row showed, so a
  stranger can be reported; a group member's new name or photo is reportable too; a blocked person
  never shows nearby. Server first.
- **A13:** `-PlainSyntheticPresses`, `-PlainMessagesFixtures` (and the `-PlainJoin*` preview
  hooks it gates), `-PlainDevAccount`, `-PlainHardwareProbe` and `-PlainNotices` are read in
  Debug builds only. `-PlainMessagesDesign` and `-PlainMessagesOpen` stay in Release, because the
  Release perf plan scrolls a long chat on them, but need an isolated run (`TestIsolation`). The
  others were already Debug-only or isolated-only.

Re-verified and holding: the policy, terms and support pages (200, text identical to `docs/`, the
provider and retention filled); usage strings; the four privacy manifests (ActiveKeyboards `54BD.1`
added 2026-12-19 for the emoji field); entitlements; export compliance (no crypto library);
account deletion; Sign in with Apple and email only; no purchases; debug scenes behind `#if DEBUG`;
no permission at launch; Packages stays on the device and the person's iCloud; Site Comments'
filter, Report and Block; countdowns reach accepted members only; on-device summaries; no Apple
emoji images bundled (4.5.6); Night Shift is not in the iOS app.

**App Privacy: done.** Published 2026-12-20 with the manifest's 12 types: Customer Support
(linked), Browsing History and Search History (not linked) were added.

**Server fixes (lane `server-review-fixes`, 2026-12-20): Fixed, the lead deploys.** All four take
effect with the next production server deploy (and, for B3, the next bot deploy). The app needs no
change.

- **Words (lane `review-words`, 2026-12-20): Done, owner-approved.** A7: the help bot says "Update Plain in the App Store." (es "Actualiza Plain en la App Store."), no TestFlight. A9: the help says "Plain is for iPhone and iPad." (es "Plain es para iPhone y iPad."), no Windows or Android. A14: one Packages sentence in both policy copies. A16: one line in the review notes for plainbrowser.com/@name and /c (notes now 3923 bytes of 4,000).
- **A6 (1.2), handles and the word list. Fixed.** Setting or changing a handle runs the Site
  Comments word list by the same whole-word rule (`.` and `_` end a word; spaced letters and plurals
  count; trailing digits are also dropped and checked). A hit is refused as reserved: the check
  answers `unavailable`/`reserved` and the set 409 `handle_reserved`, which the app already shows
  as "unavailable". Handles taken before the deploy are not checked again.
- **A11 (1.2), the request gate. Fixed.** In a DM that is a request (or a deleted request) for
  the recipient, the sender has one message bundle, as before, and now at most two control bundles
  per request (the profile the app sends with the message, and one more). A third (an edit, a
  profile, any other control) is 403 `request_pending`, which the app already holds until the
  accept, as it holds a second message: no retry loop. A retract (unsend) always goes. If the sender
  edits twice before the profile is queued, the profile waits for the accept. Migration 0050 adds
  the counter table. A reaction sent as the request's one message is still possible: the
  server cannot see a message's kind (end-to-end encrypted).
- **A12 (5.1.1(v)), `team_dms`. Fixed.** Delete Account removes Plain Team's record of its DM with
  the account, a late bot reply does not record it again, and the daily `expire_history` job
  sweeps the rows production already holds for deleted accounts (within a day of the deploy).
- **B3 (5.1.2), one provider. Fixed.** The server answers `GET /v1/team/provider` (no session)
  with its `PLAIN_TEAM_AI_PROVIDER`, the provider whose processor the policy names.
  `plain-team check-config` reads it and exits 2 when the bot's own `PLAIN_TEAM_AI_PROVIDER`
  differs, when the server has no provider, or when it cannot read it. At run time a mismatch
  already fails closed: the app's consent carries the server's provider and the bot answers no
  question whose provider is not its own.

The full list, with file and line for each fix, is in the lane's audit
(`build/app-store-audit-proof/audit.md` on the lead's Mac; not in the repo).

## Sources

All read 2026-12-06.

- App Review Guidelines, last updated 2026-10-16: https://developer.apple.com/app-store/review/guidelines/
- Preparing your app to be the default web browser: https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser
- WebKit's checks for browsers (`hasProhibitedUsageStrings`): https://github.com/WebKit/WebKit/blob/main/Source/WebKit/Shared/Cocoa/DefaultWebBrowserChecks.mm
- Describing use of required reason API: https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api
- Required-reason categories and codes (`NSPrivacyAccessedAPIType`): https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype
- App privacy details (nutrition labels): https://developer.apple.com/app-store/app-privacy-details/
- Complying with encryption export regulations: https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations
- Export compliance documentation for encryption: https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/
- `ITSAppUsesNonExemptEncryption`: https://developer.apple.com/documentation/bundleresources/information-property-list/itsappusesnonexemptencryption
- Age ratings values and definitions: https://developer.apple.com/help/app-store-connect/reference/app-information/age-ratings-values-and-definitions/
- Apps distributed in Texas: https://developer.apple.com/news/?id=2ezb6jhj and https://developer.apple.com/news/?id=8jzbigf4

## Blockers

| # | Item | Status | What |
|---|---|---|---|
| B1 | Privacy policy URL works | **Done (checked 2026-12-20: 200, text matches `docs/privacy.md`)** | `plainbrowser.com/privacy` answered 404. The server now serves it (`/privacy`, from `docs/privacy.md`); it goes live with the next production server deploy. Check `curl -sI https://plainbrowser.com/privacy` answers 200, then enter it in App Store Connect |
| B2 | Terms page and agreeing to it (1.2) | **Done (checked 2026-12-20: 200)** | `/terms` answered 404, and nothing in the app asked users to agree to terms. `docs/terms.md` is served at `/terms`; the sign-in form says "By continuing, you agree to the Terms of Use and Privacy Policy." with both as links |
| B3 | Privacy manifests | **Fixed** | No target had a `PrivacyInfo.xcprivacy`; App Store Connect refuses such uploads (since 2024-05-01). The app and the three extensions now have one; see "Privacy manifests" |
| B4 | CoreBluetooth in the binary without a usage string | **Closed (nearby-mpc lane, 2026-12-06)** | People Nearby moved to Network.framework Bonjour (Multipeer Connectivity is deprecated in iOS 27). The CoreBluetooth transport is deleted. A Release build for iOS links no CoreBluetooth in the app or any extension, and `nm -m` finds no `CBCentralManager`, `CBPeripheralManager` or `CBUUID` symbol |
| B5 | Site Comments' word filter is empty | **Fixed (word-filter lane, 2026-12-06); Owner deploys** | 1.2 asks for "a method for filtering objectionable material from being posted". `server/internal/wordlist/blocked-words.txt` (then `comments/`) now holds 249 slurs, hate terms and sexually explicit terms from LDNOOBW (en, es; CC-BY-4.0), trimmed of words with innocent uses, matched by whole words. It goes live with the next production server deploy |
| B7 | People Nearby ships dormant (2.5.19) | **Closed (nearby-mpc lane, 2026-12-06)** | People Nearby is wired whenever Info.plist lists its Bonjour service, which Release does: it ships visible and working |
| B6 | A reviewer can sign in | **Blocker (2026-12-20): Lead.** Path designed and merged to `dev` (a fresh `@plain.review` is Plain Team's friend and gets its hello at its first sign-in); the proof on production is still open ("Prove the reviewer path", `docs/app-store-submission.md`) | A fixed-code review account `@plain.review` and its friend `@plain.team` (Plain's help chat, not a review bot), safe on production: `docs/app-review-guide.md`, "The review accounts". Sign-up must stay open and under `max_accounts` while in review, and the away switch off |

## Info.plist and entitlements, every target

| Item | Status | Proof and notes |
|---|---|---|
| No prohibited browser usage strings (`NSPhotoLibraryUsageDescription`, `NSLocationAlways…`, `NSHomeKitUsageDescription`, `NSBluetoothAlwaysUsageDescription`, `NSHealth…`) | **Done** | Release `Plain.app/Info.plist` dump: none present. The extensions have no usage strings |
| Usage strings present are used and worded for what they do | **Done** | Camera (sites; in Messages a photo or video to send, the profile photo, a group's photo since 2026-12-09, and the code scanner), Microphone (sites, dictation, the sound of a video taken in Messages), Speech Recognition (`requiresOnDeviceRecognition = true`, so "nothing you say is sent anywhere" holds), Location When In Use (sites only; Plain itself only reads the status), Local Network (pages on the network, and People Nearby; `NSBonjourServices` lists `_plain-nearby._tcp`), Face ID (private tabs, hidden messages, and the Keychain's ask before a saved card is filled or shown), Photo Library Add (saving images and videos from pages and Messages). Camera also names AutoFill's card scan. Calendar, contact and 3D files open the system's own sheets (Add to Calendar, New Contact, AR Quick Look), which need no access and no usage string; Plain declares none (2026-12-09) |
| http and https in `CFBundleURLTypes` | **Done** | Default-browser requirement 1 |
| No `UIWebView` | **Done** | Not referenced anywhere |
| On launch, a field for a URL | **Done** | The browser opens on the search field; the first-run intro is skipped when Plain is launched for a link (`SceneDelegate`, `showsIntro`) |
| Opens the requested page, with nothing injected | **Done** | Dark Pages is off by default; content blocking only hides or blocks, as Safari's content blockers do, which the requirements allow |
| No Universal Links claimed | **Done** | Associated domains are `webcredentials:` only |
| Background modes | **Done** | `audio` (web audio and PiP, Safari's behavior, and Listen to Page since 2026-12-09: the system voice reading an article, started by the person, with Now Playing; 2.5.4 lists audio playback; the review notes say how to start each), `remote-notification` (CloudKit and Messages pushes), `fetch` (Messages' `BGAppRefreshTask`, identifier in `BGTaskSchedulerPermittedIdentifiers`) |
| `ITSAppUsesNonExemptEncryption = NO` | **Done** | Plain's encryption (Messages' E2EE, iCloud sync's) is Apple's operating system's only: `CryptoKit`, `Security`, `URLSession`; no crypto library of Plain's own and no algorithm implemented in the app. Apple's table: "Your app uses encryption limited to that within the Apple operating system: No documentation required in App Store Connect." If a crypto library is ever added, set `YES` and, for France, upload the French encryption declaration |
| `aps-environment` | **Done** | `development` in the file; Xcode signs App Store builds with the production environment from the distribution profile (TestFlight already works) |
| Web-browser entitlement only on the App Store bundle id | **Done** | `Plain.entitlements` (granted id) has it; `Plain.dev.entitlements` does not |
| Notification filtering entitlement | **OK, not used** | Refused by Apple (request N86APMPNY9, 2026-12-16). It is not in the entitlements; every device registers `filtering: false`, so the clear and unsend paths stay off. 1.0 ships this way (owner, 2026-12-09) |
| Dev sign-in secret | **Done** | `PlainDevAuthSecret` is empty in Release; the engine only accepts it against the dev server, which a Release build without the `.dev` suffix never talks to |

## Privacy manifests

Each executable needs its own: the app's code (all of PlainKit, linked statically) and each
extension's. `PrivacyManifestTests` (SystemIntegrationTests) scans the sources each target links
and fails when a required-reason call has no reason; it failed when the app's boot-time reason
was taken out. It is a source heuristic: it does not check that a reason code fits the use, so
review new reasons by hand against Apple's list.

| Target | Required-reason APIs and reasons |
|---|---|
| Plain | UserDefaults `CA92.1`; File timestamp `C617.1` (own and App Group files), `3B52.1` (a file picked for import); System boot time `35F9.1` (the intro music's clock, Nearby's timers); Active keyboards `54BD.1` (the reaction field opens the emoji keyboard, 2026-12-19); Disk space `E174.1` (room for an open chat's large videos before they load by themselves, 2026-12-24) |
| PlainNotifications | UserDefaults `CA92.1`; File timestamp `C617.1`; Disk space `E174.1` (through Messages) |
| PlainShare | UserDefaults `CA92.1`; File timestamp `C617.1`; Disk space `E174.1` (through Messages) |
| PlainWidgets | UserDefaults `CA92.1` |

None uses disk space; only the app uses active keyboards. Tracking: no; tracking domains: none.

## Privacy

### Policy and support URLs (5.1.1(i), 1.2)

| URL | Status |
|---|---|
| `https://plainbrowser.com/privacy` | **Done**: 200 (2026-12-20); text matches `docs/privacy.md`, with the AI provider and retention filled |
| `https://plainbrowser.com/terms` | **Done**: 200 (2026-12-20); text matches `docs/terms.md` |
| `https://plainbrowser.com/support` | **Done**: 200, shows `support@plainbrowser.com` ("Questions, reports and appeals") |

In the app: Settings > About has Privacy Policy, Terms of Use and Support; the sign-in form links
the terms and the policy. The policy now names the service providers (Railway, Cloudflare,
Resend, Apple) and says how to ask about or delete data. **Owner:** confirm a data processing
agreement is in place with Railway, Cloudflare and Resend, as the policy now says.

### App Privacy answers for App Store Connect (Owner)

Data used to track you: **No** for every type. Third-party advertising, developer advertising,
analytics, product personalization, other purposes: **none**. Every collected type below is
**linked to the user** and used for **App Functionality** only.

| Data type (App Store Connect name) | Collected | Why, and what |
|---|---|---|
| Contact Info: Email Address | **Yes** | Email sign-in: the address, kept to send sign-in codes; deleted with the account |
| Contact Info: Name | No | The name shown to friends is end-to-end encrypted in the account's profile; the server cannot read it. Sign in with Apple's name stays on the phone |
| Identifiers: User ID | **Yes** | The account id and the handle |
| Identifiers: Device ID | **Yes** | Each device's push token and public keys, to deliver messages |
| User Content: Emails or Text Messages | **Yes** | Only messages a user picks for a report (kept 90 days). Messages themselves are end-to-end encrypted: Plain cannot read them, so they are not "collected" under Apple's definition |
| User Content: Other User Content | **Yes** | Site Comments (public), likes, a report's note |
| Contacts | **Yes** | The server holds who is in which conversation, and blocks: a social graph inside Plain, which Apple counts as Contacts. Plain never reads the address book |
| User Content: Photos or Videos | **Yes** | Only a link card's picture inside a reported message (a report sends the message as received). Otherwise card images are end-to-end encrypted |
| User Content: Audio Data | No | |
| Browsing History | **Yes, not linked** (2026-12-09; was No) | Only in a summary report the person sends (the Report row on a summary, since 2026-12-08): the page's address without its query, or the addresses a Browse for Me answer was written from. No account, no device id; kept 90 days (`server/internal/aireports`, migration 0028). Otherwise Plain never tells its server which pages you visit: reading a site's comments sends only its host, with no account, and a comment's host is part of the comment the user chose to post (Other User Content) |
| Search History | **Yes, not linked** (2026-12-09; was No) | Only in a report on a Browse for Me summary: the search it answered (up to 512 bytes), with no account or device id. Otherwise searches go from the phone straight to the user's chosen engine (suggestions for engines without a working endpoint go to DuckDuckGo) and no Plain server sees them |
| Location, Health, Sensitive Info, Purchases | No | |
| Financial Info: Payment Info | No | AutoFill's saved cards are in the device's Keychain only (never synced, never backed up, never sent to Plain or anyone but the site the user fills). Apple counts data as collected when it leaves the device for the developer or a partner; this never does. Saved addresses sync through the user's own iCloud Keychain, end-to-end encrypted, which Plain cannot read |
| Usage Data: Product Interaction | **Yes** | Likes on comments, each chat's last read message (for notification counts) and the posting limits' counters, all for App Functionality |
| Usage Data: Advertising Data, Other Usage Data | No | No analytics |
| Diagnostics: Other Diagnostic Data | **Yes, not linked** (conservative; published 2026-12-08) | The server's request log: route, status, duration and an error code, with no account, device or address. No crash reporting of Plain's own. Crash Data and Performance Data: No |

**Reporting a summary and the label (2026-12-09).** The label published on 2026-12-20 has
Browsing History and Search History, both not linked
(`docs/app-store-submission.md`, item 3). Apple's optional-disclosure rule for feedback forms is
not relied on: it asks that the form show the person's name or account, and this report is
anonymous on purpose. The summary's text and reason are Other User Content, already on the label.

The app's `PrivacyInfo.xcprivacy` lists 12 collected types (since 2026-12-09: nine linked, with
Customer Support for Plain Team, and Browsing History, Search History and Other Diagnostic Data,
not linked). **2026-12-20:** the published label has the same 12. AutoFill (2026-12-07) changes no answer and adds nothing to the manifest: it collects nothing, uses no required-reason API beyond UserDefaults (already declared: the count of save offers let pass), and the Keychain and LocalAuthentication need no declaration.

## User-generated content (1.2)

| Requirement | Messages | Site Comments | Status |
|---|---|---|---|
| Filter objectionable material | E2EE, so no content filter is possible; what stands in: a stranger's request carries one text message until accepted, 3 declined requests stop that person for good, rate limits (moderation §4), Block | Word filter (LDNOOBW, trimmed; B5), link filter (URL shorteners), duplicates, rate limits, per-host switches | **Owner** deploys (B5). **Watch** for Messages: Apple has approved end-to-end encrypted messengers without content scanning, but no guideline exempts them; App Review notes must explain the request gate |
| Report offensive content | Long press, Report…; chat menu; requests; a group member's row; someone else's reaction in the who-reacted card (the reaction itself, its emoji the content); People Nearby rows | Comment menu, Report | **Done** (ugc-report-block, 2026-12-20; the server deploy prints reactions) |
| Timely response | Owner reads every report within 24 hours (moderation §10), with a push per report | Same | **Owner**: keep the 24-hour promise during review and after |
| Block abusive users | Chat menu, Block; requests; a group member's row; the who-reacted card; People Nearby rows | Comment menu, Block @handle (their comments leave the view) | **Done** (ugc-report-block, 2026-12-20) |
| Published contact | `/support` (also the App Store support URL), About > Support, the ban notice | Same | **Done** |
| Terms that do not tolerate objectionable content, agreed before posting | `/terms`, agreed at sign-in | Same (posting needs an account); rule 11 bars sexual content, nudity and graphic violence in public comments | **Fixed** (B2) |
| No anonymous or random chat | Signed-in handles, no directory or matching | Signed-in handles | **Done** |

## Accounts

| Rule | Status | Notes |
|---|---|---|
| Browsing without an account (5.1.1(v)) | **Done** | The browser needs no account; the intro's account page has Not Now |
| Delete Account in the app (5.1.1(v)) | **Done** | Passport > Delete Account (and on the ban notice), after a fresh sign-in |
| Sign in with Apple revoked on deletion | **Done** | `server/internal/auth/revocation.go` calls Apple's `/auth/revoke` |
| Sign in with Apple server notices | **Done; Owner** | `POST /v1/auth/apple/notifications` handles `consent-revoked` and `account-delete`. **Owner:** set `https://api.plainbrowser.com/v1/auth/apple/notifications` as the production App ID's Sign in with Apple server-to-server notification endpoint |
| 4.8 Login Services | **Done** | Not triggered: Plain's own email sign-in plus Sign in with Apple, no third-party social login. The Apple button is `ASAuthorizationAppleIDButton` |
| No personal data required beyond the core feature | **Done** | Name is optional; a handle is the only required field |

## Other guidelines

| Guideline | Status | Notes |
|---|---|---|
| 2.5.1 public APIs only | **Done**; **Watch** | Wallet passes, calendar files and contact cards call public classes (PassKit, EventKitUI, ContactsUI) by name after loading the framework on first use, to keep launch fast (`WalletPasses.swift`, `SystemFiles.swift`): public API, but a static scan sees `dlopen` and class names as strings. The private selectors in the tree (`_killWebContentProcess`, `_webProcessIdentifier`, `_setDragInteractionPolicy:`, `IdleProbe`, `TestKeyboard`) are all inside `#if DEBUG`; the Release binary's strings carry none of them (symbol proof) |
| 2.5.6 WebKit | **Done** | `WKWebView` only |
| 2.5.16 extensions related to the app | **Done** | Widgets (search, favorites), notifications (Messages), share (send to a chat) |
| 2.5.19 no hidden or dormant features | **Done** (B7 closed) | People Nearby ships visible and working. Launch-argument test hooks cannot be reached from an App Store install. "Update Plain" (shown when the server asks for a newer build) opens Plain's App Store page for every install (2026-12-20, A10: App Review's install can't be told from TestFlight's) |
| 3.1 payments | **Done** | No StoreKit, purchases or tips |
| 4.2 minimum functionality, 4.3 spam | **Done** | A full browser with its own engine features, sync and Messages |
| 4.5.4 push | **Done** | Notifications are asked for after sign-up, never required, never marketing; pushes carry only ciphertext |
| 5.1.2 data use | **Fixed (2026-12-20)** | No sharing for advertising, no data brokers, no analytics. Plain Team's questions go to a third-party AI only after Allow on the AI card (5.1.2(i)), or for an account that wrote to Plain Team before the card came back (owner's rule); see "Audit of 2026-12-20" |
| Debug-only scenes and dev routes | **Done** | Proofs, design prototypes, the update-intro replay (Plain Dev only) and the test sign-in are Debug or dev-server only. The Release binary names `api.dev.plainbrowser.com` only in `FixedChoices.MessagesServer`, which picks prod for the App Store bundle id |
| dSYMs | **Done** | Release `DEBUG_INFORMATION_FORMAT = dwarf-with-dsym`; the Release build writes a dSYM for the app and each extension |
| Music licensing | **Done** | `docs/research/intro-sound.md` §9; CC BY 4.0 credits (jRhodes3d, GuitarSet) in Settings > About > Intro Music and on plainbrowser.com |
| Third-party licenses | **Watch** | EasyList is bundled under its GPL-3.0 option, autoconsent under MPL-2.0 (decisions, "Content blocking", "Cookie banners"). The FSF holds that App Store terms conflict with the GPL; App Review does not check this, but a rights holder could ask for removal. Part of the lawyer's read |

## Age rating (Owner, in App Store Connect)

| Question | Answer | Why |
|---|---|---|
| Unrestricted Web Access | **Yes** | A browser. This alone makes the rating **16+** |
| User-Generated Content | **Yes** | Site Comments |
| Messaging and Chat | **Yes** | Messages |
| Social Media | **Yes** (conservative) | Public comment threads with likes. No effect on the rating, already 16+ |
| Advertising, Parental Controls, Age Assurance | No | |
| Content descriptors (violence, sexual content, profanity, gambling and so on) | None | Plain makes no such content; what sites show is covered by Unrestricted Web Access, and what users write by User-Generated Content (the terms bar explicit content in public comments) |

**Texas (SB 2420, in force for new Texas Apple Accounts since 2026-06-04):** Apple says developers
"may need to" adopt the Declared Age Range API and PermissionKit's Significant Change API, and must
keep the age rating current. It is a legal duty, not an App Review check. **Owner:** decide with
the lawyer whether Plain needs it before the public build.

## Export compliance (Owner, in App Store Connect)

`ITSAppUsesNonExemptEncryption = NO` answers the questions for every build. If App Store Connect
ever asks: Plain uses encryption, only the encryption in Apple's operating system, no proprietary
algorithms. Plain is a mass-market product; Apple's table asks for no documents in that case.

## Owner to-dos

0. **2026-12-20:** decide on Plain Team's AI consent (5.1.2(i)); approve the new review notes; republish App Privacy with 12 types (see "Audit of 2026-12-20").
1. Done: `/privacy` and `/terms` answer 200 (checked 2026-12-20).
2. App Store Connect: privacy policy URL `https://plainbrowser.com/privacy`, support URL `https://plainbrowser.com/support`.
3. App Store Connect: the App Privacy answers above.
4. App Store Connect: the age rating answers above (16+).
5. Deploy the server with the seeded word filter (B5).
6. App Review notes: a demo account and how to sign in; that Messages is end-to-end encrypted, so moderation is report-based (the terms, Report, Block, the 24-hour review); sign-ups open during review (B6).
7. Developer portal: Sign in with Apple server notification URL on the production App ID.
8. Confirm data processing agreements with Railway, Cloudflare and Resend.
9. The lawyer's read of `docs/terms.md`, the GPL question and Texas SB 2420.
10. Done (nearby-mpc lane): no CoreBluetooth reference in the Release binary (B4) and no dormant Nearby code (B7).

## Proofs

From a Release build of `store-ready` (generic iOS, unsigned), on test Mac 1:

- **Info.plist** (`plutil -p Plain.app/Info.plist`): usage strings are Camera, Face ID, Local
  Network, Location When In Use, Microphone, Photo Library Add, Speech Recognition, nothing else;
  `ITSAppUsesNonExemptEncryption => false`; `PlainDevAuthSecret => ""`. The three extensions carry
  no usage strings.
- **Privacy manifests in the bundle:** `Plain.app` `[UserDefaults CA92.1, FileTimestamp C617.1
  3B52.1, SystemBootTime 35F9.1]`; `PlainNotifications.appex` and `PlainShare.appex`
  `[UserDefaults CA92.1, FileTimestamp C617.1]`; `PlainWidgets.appex` `[UserDefaults CA92.1]`.
- **Required-reason symbols each binary imports** (`nm -u`), all covered: Plain `NSUserDefaults`,
  `NSFileModificationDate`, `URLResourceValues.creationDate`, `.contentModificationDate`,
  `mach_absolute_time`; Notifications and Share `NSUserDefaults`, `NSFileModificationDate`;
  Widgets `NSUserDefaults`.
- **CoreBluetooth (B4):** reads empty since the nearby-mpc lane: `otool -L` shows no
  CoreBluetooth in `Plain` or any extension, and `nm -m` finds no `CB*` symbol (Release, iOS,
  2026-12-06).
- **Private API:** `strings` over all four binaries finds none of `_killWebContentProcess`,
  `_webProcessIdentifier`, `_setDragInteractionPolicy`, `_isPlayingAudio`,
  `TIPreferencesController`, `UIViewAnimationState`, `allWindowsIncludingInternalWindows`, `localhost:`.
  `https://api.dev.plainbrowser.com` is present (the server choice's table), unreachable from the
  App Store bundle id.
- **Build settings (Release):** `DEBUG_INFORMATION_FORMAT = dwarf-with-dsym`,
  `ENABLE_TESTABILITY = NO`; dSYMs written for `Plain.app` and the three extensions.
- **Tests:** `PrivacyManifestTests` 2 of 2 pass; with the app's boot-time reason removed it fails
  ("Plain uses [systemUptime, mach_absolute_time] but its manifest has no reason for
  NSPrivacyAccessedAPICategorySystemBootTime"). `StoreReadinessUITests` 2 of 2 pass on an iPhone
  17 simulator (the terms line and its two links; About's three rows). Go: `TestLegalPages`,
  `TestLegalCopies`, `TestRenderDoc`, and the apex route table in `app_test.go`, all pass.
