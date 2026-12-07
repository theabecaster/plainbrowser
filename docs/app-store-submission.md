# App Store submission

The App Store listing for Plain 1.0, set up in App Store Connect on 2026-12-07 so that, once a
shippable build exists, the owner picks the build and submits. The audit behind it is
`docs/app-store-readiness.md` (privacy label, age rating, guidelines, proofs).

App: ASC app `6839659861`, bundle `dev.abrahamgonzalez.plainbrowser`, team `R2PVQ496X7`, SKU `002`,
primary locale en-US. Version: iOS `1.0`, state Prepare for Submission.

Status words: **Done (API)** set through the App Store Connect API and read back on 2026-12-07;
**Owner** only the owner can do it (web UI, an agreement, a decision); **At submit** happens when
the build is chosen.

Sources (read 2026-12-07): App Store Connect Help "Screenshot specifications", "Age ratings values
and definitions", "Manage app privacy", "Manage European Union Digital Services Act trader
requirements", "Overview of Accessibility Nutrition Labels"; developer news `kkphp5qo` (iPhone Duo
screenshots, 2026-10-05), `yxkh08us` (new age rating questions, due 2027-01-12), `sg176nne` and
`2ezb6jhj` (Texas), `f5zj08ey` (Utah, Louisiana); the App Store Connect OpenAPI spec 4.6.1.

## What still needs the owner, in order

1. **Marketing version.** The ASC version is `1.0`; `project.yml` has `MARKETING_VERSION: "0.1.0"`, and
   App Store Connect attaches only a build whose version string equals the version's. Set
   `MARKETING_VERSION: "1.0"` before the release build (recommended), or rename the ASC version to
   match the build. Builds uploaded so far are all `0.1.0`.
2. **App name.** "Plain" and "Plain Browser" are taken by other accounts (App Store Connect answers
   `DUPLICATE.DIFFERENT_ACCOUNT`). The name is now **Plain: Web Browser** (was "Plain Browser App").
   Also free on 2026-12-07: "Plain Web Browser", "Plain – Web Browser". The Home Screen name stays
   "Plain" (`CFBundleDisplayName`). A trademark claim is the only way to "Plain".
3. **App Privacy** (web UI only; no API). App Store Connect > Plain > App Privacy:
   - Privacy Policy URL: `https://plainbrowser.com/privacy` (already set on the app; the page answers 200).
   - "Do you or your third-party partners collect data from this app?" **Yes**.
   - Tick exactly these types, and for each answer: used for **App Functionality** only; **linked
     to the user: Yes**; **used for tracking: No**.

     | Category | Type | Why (for the owner, not entered) |
     |---|---|---|
     | Contact Info | Email Address | Email sign-in codes; deleted with the account |
     | Identifiers | User ID | Account id and handle |
     | Identifiers | Device ID | Each device's push token and public keys, to deliver messages |
     | User Content | Emails or Text Messages | Only messages a user picks for a report (kept 90 days); messages themselves are end-to-end encrypted |
     | User Content | Photos or Videos | Only a link card's picture inside a reported message |
     | User Content | Other User Content | Site Comments (public), likes, a report's note |
     | Contacts | Contacts | Who is in which conversation, and blocks (a social graph inside Plain; Plain never reads the address book) |
     | Usage Data | Product Interaction | Likes on comments, each chat's last read message, posting-limit counters |

   - Leave unticked: Name, Phone, Physical Address, Other Contact Info, Health, Fitness, Financial,
     Location, Sensitive Info, Browsing History, Search History, Purchases, Audio Data, Gameplay,
     Customer Support, Advertising Data, Other Usage Data, Diagnostics, Other Data.
   - Press **Publish**. The table matches `Plain/PrivacyInfo.xcprivacy` and `docs/app-store-readiness.md`.
4. **EU Digital Services Act trader status** (web UI only, Account Holder or Admin). Business >
   Compliance, then per app. Plain is free and has no payments, so **non-trader** is the likely
   answer for an individual developer; a trader must publish an address, phone and email on the
   App Store in the EU. This is the owner's legal call: the address and phone would be public. Without
   an answer, EU storefronts are not available.
5. **Agreements.** A free app needs only the Free Apps agreement, which every developer account
   accepts with the Program License Agreement. The API cannot read agreements: check Business >
   Agreements shows no pending agreement (an updated agreement blocks submission until accepted).
   No paid agreement, tax or banking is needed.
6. **Demo account for App Review** (decision). See "App Review" below.
7. **Accessibility Nutrition Labels** (optional, voluntary today). Two drafts exist (iPhone, iPad);
   check and publish them, or delete them. See below.
8. **Earlier owner items still open** (`docs/app-store-readiness.md`, "Owner to-dos"): the Sign in
   with Apple server notification URL on the production App ID; data processing agreements with
   Railway, Cloudflare and Resend; the lawyer's read (terms, GPL, Texas); the production word
   filter deployed (B5). `/privacy`, `/terms` and `/support` answer 200 (checked 2026-12-07).

## What is set (Done, API)

### App information

| Field | Value |
|---|---|
| Name (en-US) | Plain: Web Browser |
| Subtitle | Fast, calm, private browsing |
| Privacy Policy URL | https://plainbrowser.com/privacy |
| Privacy Choices URL | none |
| Primary category | Utilities (where Safari's peers sit) |
| Secondary category | Productivity |
| Content Rights | Contains third-party content, with the rights to it (`USES_THIRD_PARTY_CONTENT`): a browser shows the web; bundled lists and music are licensed (decisions, readiness "Music licensing", "Third-party licenses") |
| Age rating | **16+** (Apple computes it). See below |
| Price | Free (USD base, tier 0) |
| Availability | 174 of 175 storefronts, and new storefronts automatically. Not China mainland: Apple needs an ICP filing number for a new app there, which Plain doesn't have |

### Age rating answers

| Question | Answer |
|---|---|
| Unrestricted Web Access | Yes (sets 16+) |
| User-Generated Content | Yes (Site Comments) |
| Messaging and Chat | Yes (Messages) |
| Social Media | Yes, conservative (public comment threads with likes; 13+, below 16+) |
| Social Media Disabled for Users Under 13 | No (Plain doesn't call the Declared Age Range API) |
| Advertising, Parental Controls, Age Assurance, Shared Location, Health or Wellness Topics, Dating and Relationships, Gambling, Loot Boxes | No |
| Every frequency descriptor (violence, sexual content, profanity, alcohol, horror, mature themes, medical, contests, simulated gambling, weapons) | None |
| Override | None |

The new questions (Shared Location, Dating and Relationships; Apple's deadline 2027-01-12) are answered.

**Texas (SB 2420), Utah, Louisiana.** In force for new accounts in those states (Texas since
2026-06-04). Nothing to set in App Store Connect beyond a correct age rating; a later rating change
counts as a significant change. Apple asks developers to consider the Declared Age Range API,
PermissionKit's significant-change API and the `RESCIND_CONSENT` notification. Plain is 16+, has no
purchases and needs no account to browse; whether it must adopt those APIs is the lawyer's call
(readiness, Owner to-do 9). Not a submission blocker.

### Version 1.0 (en-US)

| Field | Value |
|---|---|
| Promotional text (139 of 170) | A fast, quiet browser. Ads, trackers and cookie banners stay off every site, and Messages lets you chat with friends, end-to-end encrypted. |
| Keywords (95 of 100 bytes) | `ad blocker,private,reader,tabs,tracker,privacy,encrypted,chat,messages,duo,split view,dark mode` |
| Support URL | https://plainbrowser.com/support |
| Marketing URL | https://plainbrowser.com |
| Copyright | 2026 Abraham Gonzalez |
| What's New | Not editable on a first version (App Store Connect: "cannot be edited at this time"); it opens with 1.1 |
| Release | **Manually release this version** (was "automatically after approval"): approval never publishes by itself |
| Description | Below |

Description (1,806 of 4,000):

```
Plain is a web browser that stays out of the way. It opens fast, scrolls smoothly and keeps its controls small and quiet, so the page gets the screen.

BLOCKING, ON BY DEFAULT
Ads, trackers and cookie banners stay off every site. If a site breaks, turn blocking off for that site alone, and Plain remembers.

READER
Articles without the clutter: just the words, on a clean page.

TABS
Tabs as cards, or as a strip or sidebar on wide screens. Swipe the address bar to move between them. Tabs you leave for a week move to a searchable archive.

PRIVATE TABS
No history, and their site data goes when you close them. They lock when you leave Plain, and Face ID, Touch ID or your passcode opens them again.

MESSAGES
Chat with friends and groups right in Plain, and send them the page you are on. What you send is end-to-end encrypted: only the phones in the conversation can read it, not Plain's server. Add friends by username, by scanning their code, or with People Nearby. Messages is optional and needs a free account. Browsing never does.

SITE COMMENTS
One public comment thread for each site, when you want to talk about it. Plain never tells its server which pages you visit.

MADE FOR IPHONE DUO AND IPAD
Unfold for two pages side by side, your tabs in a sidebar, and Reader beside the page.

AND THE REST
Page Appearance shows any site dark or light. Find on Page, Translate, Zoom, Favorites, Reading List, History and Profiles. Summarize Page and Browse for Me, written on your phone by Apple Intelligence where your phone supports it. iCloud syncs your tabs, favorites, reading list and recent history, encrypted on your device first. Widgets, and keyboard shortcuts when a keyboard is attached.

PRIVACY
No analytics, no ads, no tracking. Browsing needs no account and uses no server of Plain's.
```

Where each claim comes from: blocking, per-site switch and memory (`docs/ui-reference.md`, Site
Settings); Reader (decisions, "Reader"); tabs, archive after a week (decisions, "Archive after a
week by default"); private tabs and the lock (`docs/state-rules.md`, "Private lock"; privacy policy);
Messages' encryption scope, People Nearby, the code scanner, Site Comments never learning pages
(`docs/privacy.md`); Duo and iPad (decisions, "M3 Duo layouts", "iPad: the Duo's inner screen",
the side pane); the rest (README, privacy policy: sync is the last month of history). "End-to-end
encrypted" covers what is sent in Messages (text, cards, reactions, edits, receipts), not Site
Comments, which are public; the server still sees handles, membership and timing, which the
listing doesn't deny.

### App Review information

| Field | Value |
|---|---|
| Contact (name, phone, email) | Copied from the app's TestFlight beta review contact (not printed here) |
| Sign-in required | No: browsing needs no account; Messages is optional |
| Demo account | None yet (owner decision below) |
| Notes | Below |

```
Plain is a web browser. Every browsing feature works without an account.

Messages is optional: end-to-end encrypted chat between Plain users. It needs a free account. To try it, open any page, tap the More (•••) button, then Messages. Choose Continue with Apple (any Apple Account) or Continue with Email (we email a 6-digit code; there is no password), then pick a name and a username. Sign-up is open and needs no invite.

To exchange messages you need a second account on another device: add each other by username.

Site Comments: on any page, More (•••), then Site Comments. Reading needs no account; posting needs the same account as Messages.

Moderation (Guideline 1.2): Messages are end-to-end encrypted, so our server cannot read them. Every person, message and comment has Report and Block. Comments pass a word and link filter. Reports are reviewed within 24 hours. A stranger's request carries one message until it is accepted. Users agree to the Terms of Use (https://plainbrowser.com/terms) when they sign in. Delete Account is in the Passport (the account screen).

Encryption: Plain uses only the encryption built into iOS (CryptoKit, Security, URLSession). ITSAppUsesNonExemptEncryption is NO.

Plain asks for camera, microphone and location only when a website asks (and the camera to scan a friend's code, the microphone for dictation in the search field).
```

**Demo account (Owner decision).** Reviewers can sign up themselves with Sign in with Apple, so a
demo account is not strictly needed, but they cannot see a conversation alone. Recommended: two
review accounts on production, `plainreview` and `plainreview2`, made by the owner with Sign in
with Apple on two test Apple Accounts the owner holds, friends with each other and with a short
conversation, and the second account's phone left signed in. Then put in Review Information:
Sign-in required **Yes**, user name: the first account's Apple Account email, password: its
password, and add to the notes: "Account plainreview is already friends with plainreview2; open
Messages to see a conversation." Sign-ups must stay open and under `max_accounts`, and the away
switch off, while in review (readiness B6).

### Export compliance

`ITSAppUsesNonExemptEncryption = NO` in `Plain/Info.plist`; every uploaded build reads
`usesNonExemptEncryption: false`, so App Store Connect asks nothing at submission. Plain uses only
the operating system's encryption (decision in `docs/app-store-readiness.md`, "Export compliance").
If a crypto library is ever added: set it to YES and answer the questions.

### Accessibility Nutrition Labels (drafts, Owner publishes)

Voluntary today. Two drafts exist (iPhone, iPad), not published, with only what the project has
checked: **Dark Interface**, **Larger Text** (the matrix's AX3 rows), **Reduced Motion**
(`Motion.prefersCrossfade`, the `17-motion` row). VoiceOver, Voice Control, Sufficient Contrast,
Differentiate Without Color, Captions and Audio Descriptions are No until someone runs Apple's
evaluation criteria over the common tasks. Publish from App Store Connect > Accessibility, or
`PATCH /v1/accessibilityDeclarations/<id>` with `publish: true`.

## Screenshots

`scripts/store-shots.sh` makes them from real captures: `PlainUITests/StoreShotsTests` launches
Plain on `plain-store-*` simulators (status bar 9:41, light), on Plain's own pages
(plainbrowser.com) and the Messages store world (`-PlainMessagesDesign store`: made-up friends,
no link cards, nothing failed), and `scripts/store-frame.swift` frames each one on Paper with a
New York headline from `scripts/store-shots.json`. `node scripts/store-upload.mjs
build/store-shots/framed` replaces the version's screenshots. No third-party sites, logos or real
people appear.

| Set | Required | Size (px) | Simulator | API |
|---|---|---|---|---|
| iPhone 6.9" | Yes (one iPhone set is required; the smaller iPhones scale from it) | 1320x2868 portrait | iPhone 18 Pro Max | `APP_IPHONE_67` |
| iPad 13" | Yes (the app runs on iPad; 12.9" and 11" scale from it) | 2064x2752 portrait | iPad Pro 13-inch (M5) | `APP_IPAD_PRO_3GEN_129` |
| iPhone Duo | Optional now, required from April 2027; adds the "made for iPhone Duo" badge | inner 2853x2007 landscape | iPhone Duo, opened in Device Hub | Asset Library, `APP_SCREENSHOT` / `IPHONE_DUO_PROFILE` |

SHOTS_STATUS

**App Preview video (recommended, not made).** One 15 to 30 second preview for the 6.9" set
(886x1920 for Duo, 1290x2796 or similar for iPhone; App Store Connect Help, "App preview
specifications"): the address bar's search, a swipe between tabs, the switcher's zoom, the
private lock, a message arriving. Motion is Plain's strength and a still can't show it. Optional.

## When a shippable build exists: swap in the build

1. Make sure `project.yml` `MARKETING_VERSION` equals the ASC version (`1.0`; owner item 1).
2. Upload: `scripts/testflight.sh <notes-file>` archives and uploads to App Store Connect and waits
   for `VALID` (TestFlight groups as usual). Every upload is available to the App Store version too.
3. App Store Connect > Plain > iOS App 1.0 > Build: **Add Build**, pick it. (API:
   `PATCH /v1/appStoreVersions/dc6318ed-770b-4641-bcb3-184740e18af7/relationships/build` with the
   build id.)
4. Export compliance: no question appears (`ITSAppUsesNonExemptEncryption = NO`). If it does
   appear: "Uses encryption: Yes, only encryption within Apple's operating system; exempt", no documents.
5. Check the owner items above are done (App Privacy published, DSA answered, agreements clear,
   demo account in Review Information if chosen).
6. **Add for Review**, then **Submit to App Review**. Release is manual: after approval, press
   **Release This Version**.

## Read back on 2026-12-07

READBACK
