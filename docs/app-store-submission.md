# App Store submission

The App Store listing for Plain 1.0, set up in App Store Connect on 2026-12-07 so that, once a
shippable build exists, the owner picks the build and submits. The audit behind it is
`docs/app-store-readiness.md` (privacy label, age rating, guidelines, proofs).

App: ASC app `6839659861`, bundle `dev.abrahamgonzalez.plainbrowser`, team `R2PVQ496X7`, SKU `002`,
primary locale en-US. Version: iOS `1.0`, state Prepare for Submission. Audited again against
`dev` on 2026-12-09 ("Audit of 2026-12-09", at the end).

Status words: **Done (API)** set through the App Store Connect API and read back on 2026-12-07;
**Owner** only the owner can do it (web UI, an agreement, a decision); **At submit** happens when
the build is chosen.

Sources (read 2026-12-07): App Store Connect Help "Screenshot specifications", "Creative assets
specifications", "Manage your App Store assets", "Age ratings values
and definitions", "Manage app privacy", "Manage European Union Digital Services Act trader
requirements", "Overview of Accessibility Nutrition Labels"; developer news `kkphp5qo` (iPhone Duo
screenshots, 2026-10-05), `yxkh08us` (new age rating questions, due 2027-01-12), `sg176nne` and
`2ezb6jhj` (Texas), `f5zj08ey` (Utah, Louisiana); the App Store Connect OpenAPI spec 4.6.1.

## What still needs the owner, in order

Checked in App Store Connect on 2026-12-08: items 3 (App Privacy, published with 9 data types), 4 (Digital Services Act, declared non-trader, active) and 5 (Free Apps Agreement active until 2027-04-07; the Paid Apps Agreement is not needed) are done. If a later change adds a data type (for example a report on an AI summary), publish App Privacy again. China mainland shows two rows with missing information (Security Assessment, AI Generated or Synthetic Content); they affect only that storefront.

0. **The notification filtering entitlement: refused by Apple (2026-12-16), not a blocker.** It was the
   owner's own gate for 1.0 until 2026-12-09 (owner: "I think we can release now and quickly
   release hotfixes after as we keep working on it; mainly I want to make it easy for people to
   install this app"). 1.0 goes to App Review without
   `com.apple.developer.usernotifications.filtering` (request **N86APMPNY9**, refused). What ships: a notification already on
   screen stays there when its message is unsent or edited, and the review notes say so
   (NOTIFICATIONS, below). What App Review
   sees with and without it: `docs/app-review-guide.md`, "Notifications".
1. **Marketing version: set on the release candidate, not on `dev`** (owner, 2026-12-09).
   **Done: 1.0 was submitted on 2026-12-22 with build 2612220022. It was
   approved and released the same day (tag `v1.0`). Next: `1.1.0`, from `dev`**
   (`docs/workflow.md`, "Branches"). Before that:
   `dev` builds stayed `0.1.0`; when the owner names a release candidate, set
   `MARKETING_VERSION: "1.0"` in `project.yml` on the commit merged into `main`, the ASC
   version's string; the app and its three extensions read it. Every build before this is
   `0.1.0`: none of them is the 1.0 build. The build on version 1.0 today is `2612070846`
   (0.1.0, attached through the API, which did not check the version); "The 1.0 build", below,
   replaces it with one whose version matches.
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
     | User Content | Emails or Text Messages | Only a report's messages: the ones the user picks and the context shown before Send (kept 90 days); messages themselves are end-to-end encrypted |
     | User Content | Photos or Videos | Only a link card's picture inside a reported message |
     | User Content | Other User Content | Site Comments (public), likes, a report's note |
     | Contacts | Contacts | Who is in which conversation, and blocks (a social graph inside Plain; Plain never reads the address book) |
     | Contact Info | Name | A friend's name in a mention in a Site Comment, and in a report on a person nearby (since 1.1.0, 2026-12-27: add it in App Store Connect with that version) |
     | Usage Data | Product Interaction | Likes on comments, each chat's last read message, posting-limit counters |

   - Recommended, conservative: also tick **Diagnostics > Other Diagnostic Data**, App
     Functionality, **not linked** to the user, no tracking. The server's request log keeps the
     route, status, duration and an error code per request (`server/internal/httpx/middleware.go`),
     with no account, device or IP address. Leaving it unticked is defensible for logs with no
     identifier; ticking it costs nothing and can't be wrong.
   - Leave unticked: Phone, Physical Address, Other Contact Info, Health, Fitness, Financial,
     Location, Sensitive Info, Browsing History, Search History, Purchases, Audio Data, Gameplay,
     Customer Support, Advertising Data, Other Usage Data, Crash Data, Performance Data, Other Data.
   - Press **Publish**. The table matches `Plain/PrivacyInfo.xcprivacy` and `docs/app-store-readiness.md`.
   - **Reporting a summary (found 2026-12-09): two more types. Done: published 2026-12-20, 12 types
     in all, with Customer Support.** The Report row
     on a summary (on `dev` since 2026-12-08) sends Plain's server the summary's text, a reason
     and the page's address, or for Browse for Me the search and the addresses it was written
     from: no account, no device id, kept 90 days (`docs/privacy.md`, "Reporting a summary").
     Browsing History and Search History are each App Functionality, not linked to the user, no
     tracking.
     The product page then shows both under "Data Not Linked to You"; the manifest already says
     so. Not relied on: Apple's "optional disclosure" rule for feedback forms asks that the form
     show the person's name or account, and this report is anonymous on purpose (Codex round 1
     and the risk audit both read it this way). If the owner would rather not show Browsing
     History on a browser's label, the other honest way is a build whose report sends no
     address or search; that is a product change, not a label choice.
4. **EU Digital Services Act trader status** (web UI only, Account Holder or Admin). Business >
   Compliance, then per app. Price alone doesn't decide it: a trader is anyone acting for purposes
   of their trade, business, craft or profession (Apple's DSA guidance). A trader must publish an
   address, phone and email on the EU App Store, so this is the owner's call, with the lawyer if
   unsure. Without an answer, EU storefronts are not available.
5. **Agreements.** A free app needs only the Free Apps agreement, which every developer account
   accepts with the Program License Agreement. The API cannot read agreements: check Business >
   Agreements shows no pending agreement (an updated agreement blocks submission until accepted).
   No paid agreement, tax or banking is needed.
6. **Demo account for App Review** (built on `review-ready`; the lead runs the steps in
   `docs/app-review-guide.md`, "The lead's order"). Review Information then takes the address
   and the code (below).
7. **Accessibility Nutrition Labels** (optional, voluntary today). Two drafts exist (iPhone, iPad);
   check and publish them, or delete them. See below.
8. **Moderation gates (Guideline 1.2, block submission):**
   - **Word filter: must be on in production.** The deployed server must load its word list
     from `PLAIN_BLOCKED_WORDS` (`docs/messages-prod-deploy.md` section 10), and comments mode must
     be `on`. The lead's check, in the app as `@plain.review` on plainbrowser.com's comments: post a word from
     `server/internal/wordlist/blocked-words.txt`; the composer must refuse it (`blocked_text`)
     and nothing must appear.
   - **Reports must reach a person: blocker until checked.** A report queues a push to every
     device of an account in `moderators`. Before submitting, the lead checks that production
     has at least one moderator, and adds the owner's production account if not, with the owner signed in to Plain
     (App Store or TestFlight build) on his phone with notifications allowed:
     `railway ssh -- ./plain-server moderators add @<owner's handle>` (linked to
     `plainbrowser-prod`, service `plain-server`). Then one test report from another account
     must push "New report" to the owner's phone. The hourly `report_reminder` job (running)
     sends "Report waiting" for a report still open after 20 hours.
   - Someone reads reports within 24 hours during review and after, as the review notes
     promise: `railway ssh -- ./plain-server reports list`.
9. **Earlier owner items still open** (`docs/app-store-readiness.md`, "Owner to-dos"): the Sign in
   with Apple server notification URL on the production App ID; data processing agreements with
   Railway, Cloudflare and Resend; the lawyer's read (terms, GPL, Texas); the production word
   filter (item 8). `/privacy`, `/terms` and `/support` answer 200 (checked 2026-12-07).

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
| Age rating | 16+ by Apple's table for these answers. The API's computed field still reads `SEVENTEEN_PLUS` (the old scale's name for the same answers), France 18, Brazil self-rated 16; check the App Information page shows 16+ |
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
| Promotional text (152 of 170) | A fast, quiet browser. Plain blocks known ads, trackers and cookie banners on every site, and Messages lets you chat with friends, end-to-end encrypted. |
| Keywords (95 of 100 bytes) | `ad blocker,private,reader,tabs,tracker,privacy,encrypted,chat,messages,duo,split view,dark mode` |
| Support URL | https://plainbrowser.com/support |
| Marketing URL | https://plainbrowser.com |
| Copyright | 2026 Abraham Gonzalez |
| What's New | Not editable on a first version (App Store Connect: "cannot be edited at this time"); it opens with 1.1 |
| Release | **Manually release this version** (was "automatically after approval"): approval never publishes by itself |
| Description | Below |

Description (2,075 of 4,000):

```
Plain is a web browser that stays out of the way. It opens fast, scrolls smoothly and keeps its controls small and quiet, so the page gets the screen.

BLOCKING, ON BY DEFAULT
Plain blocks known ads, trackers and cookie banners on every site. If a site breaks, turn blocking off for that site alone, and Plain remembers.

READER
The article, without the clutter, on a clean page.

TABS
Tabs as cards, or as a strip or sidebar on wide screens. Swipe the address bar to move between them. Tabs you leave for a week move to a searchable archive.

PRIVATE TABS
Private visits stay out of your history, and their site data is cleared when you close your last private tab. On a device with a passcode, private tabs lock when you leave Plain (unless one is playing sound or video), and Face ID, Touch ID or your passcode opens them again.

MESSAGES
Chat with friends and groups right in Plain, and send them the page you are on. What you send is end-to-end encrypted: only the devices in the conversation can read it, and Plain's server can't, unless you report a message. Add friends by username, by scanning their code, or with People Nearby. Messages is optional and needs a free account. Browsing never does.

SITE COMMENTS
One public comment thread for each site, when you want to talk about it. Opening a site's comments tells Plain's server the site's name, never the page you are on.

MADE FOR IPHONE DUO AND IPAD
Unfold for two pages side by side, your tabs in a sidebar, and Reader beside the page.

AND THE REST
Page Appearance shows any site dark or light. Listen to Page reads an article aloud, with the screen locked too. Find on Page, Translate, Zoom, Favorites, Reading List, History and Profiles. Summarize Page and Browse for Me, written on your device by Apple Intelligence where it supports it. iCloud syncs your tabs, favorites, reading list and recent history, encrypted on your device first. Widgets, and keyboard shortcuts when a keyboard is attached.

PRIVACY
No analytics, no ads, no tracking. Browsing needs no account and doesn't use a server of Plain's.
```

Where each claim comes from: blocking, per-site switch and memory (`docs/ui-reference.md`, Site
Settings); Reader (decisions, "Reader"); tabs, archive after a week (decisions, "Archive after a week, for everyone"); private tabs and the lock (`docs/state-rules.md`, "Private lock"; privacy policy);
Messages' encryption scope, People Nearby, the code scanner, Site Comments never learning pages
(`docs/privacy.md`); Duo and iPad (decisions, "M3 Duo layouts", "iPad: the Duo's inner screen",
the side pane); the rest (README, privacy policy: sync is the last month of history); Listen to Page
(decisions, "Listen to Page"); the comments line says "never the page you are on" because a
summary report, which the person sends by choice, is the one thing that carries a page's
address to Plain's server (privacy policy, "Reporting a summary"). "End-to-end
encrypted" covers what is sent in Messages (text, cards, photos, reactions, edits, receipts, the
profile, a group's name and photo), not Site
Comments, which are public; the server still sees handles, membership and timing, which the
listing doesn't deny, and a report shares the reported messages with Plain, which it says.
Blocking says "known" (lists, not a promise); private tabs say their site data clears with the
last private tab and that the lock needs a passcode (`PrivateLockRules`); Reader keeps images, so
it isn't "just the words". Codex reviewed the copy and this checklist on 2026-12-07 (18 findings,
all fixed or recorded here).

### App Review information

Set in App Store Connect when the build is chosen. The review accounts and why they're safe are in
`docs/app-review-guide.md` ("The review accounts") and decisions ("App Review: the review accounts").

| Field | Value |
|---|---|
| Contact (name, phone, email) | Copied from the app's TestFlight beta review contact (not printed here) |
| Sign-in required | **Yes** |
| User name | The reviewer's address: `scripts/review-account.sh address` (Keychain `plain-review-account`). It is never written in the repo |
| Password | The reviewer's fixed 6-digit code: `scripts/review-account.sh code` copies it to the clipboard |
| Attachment | `~/plainbrowser/build/review-video/plain-review-demo-v3.mp4` on the owner's Mac, 103 seconds, recorded 2026-12-08 (guide, Gap 3): the bar's Messages button, the sign-in with the address and code blurred, Plain Team's hello and reply, a YouTube post in Post View sent to Plain Team with Send in Plain as a link card, Site Comments on plainbrowser.com, and Settings > AutoFill. Gitignored, so it stays outside the repo; the lead attaches it |
| Notes | Below (3998 bytes of 4,000 with the placeholder; the pasted code is shorter) |

```
Plain is a web browser for iPhone and iPad (iOS and iPadOS 27.2 or later). Free, no purchases, no ads. Browsing needs no account. Messages (end-to-end encrypted chat) and posting Site Comments need a free account: please use the demo account.
No account is needed to browse. On the last page of the introduction, tap Not Now.

SIGN IN (no email is sent)
1. Tap Messages (two speech bubbles) beside the address field.
2. Tap Continue with Email, type the User Name above, tap the arrow beside it.
3. Type the Password above as the 6-digit code. It is this address's fixed code and never expires. No email arrives, whatever the screen says.
4. If it asks for a name, leave it blank and tap Continue.
Sign-in code: <paste at submission>
The account is @plain.review. If Messages says "Looking for your messages", tap Start Fresh, and confirm.

MESSAGES
About 15 seconds after sign-in, Plain Team (@plain.team), Plain's help chat, says hello. Write to it: a card asks "Answer with Plain's AI?". Allow: Plain's AI answers. Not Now: automatic answers from our help pages. Send a photo or link, or touch and hold a message. Add Friends (person+): by username or code. Nearby needs two devices on one Wi-Fi.

SITE COMMENTS
Open plainbrowser.com/support in a regular (not private) tab. Tap the comment bubble in the address field, or More (•••), then Comments. Tap a name on a comment: a stranger's card shows Add (a friend request).

USER CONTENT (1.2)
- Terms (plainbrowser.com/terms), agreed at sign-in: no tolerance for objectionable content or abusive users.
- Filter: public comments pass a word and link filter. Messages are end-to-end encrypted, so our server cannot read or filter them; instead a stranger's request carries one message until accepted, and sending is rate-limited.
- Report: touch and hold someone else's message or comment (Plain Team's), Report. A chat: tap its name, then •••, then Report…. A friend request: its •••. A report sends us the messages you pick.
- Block: same menus, Block @username. Their comments leave at once and they can't message you. A group has Report… and Leave Group.
- We review every report within 24 hours, remove content that breaks the rules and end abusive accounts.
- Contact: Settings > About > Support.

DELETE ACCOUNT
Messages, your picture (top right), Delete Account (last row). It may ask for the same code. If you delete the demo account, write to us and we restore it within hours.

DEFAULT BROWSER
Settings > Apps > Default Apps > Browser App > Plain. Links from other apps then open in Plain. Links an installed app claims still open in that app.
Links to plainbrowser.com/@name and plainbrowser.com/c open a profile or Site Comments inside Plain, not a web page.

BACKGROUND AUDIO
Open en.wikipedia.org/wiki/Web_browser, tap More (•••), then Listen to Page. Lock the screen: the system voice keeps reading, with Now Playing controls on the lock screen. To stop: the headphones in the address field, Stop Listening. A page's own audio also plays on, as in Safari; a video pauses when you leave Plain unless it is in Picture in Picture or on AirPlay.

NOTIFICATIONS
Optional. Known limit in 1.0: a delivered notification stays on screen when its message is later unsent or edited; the chat shows the current state.

AI
Summarize Page and Browse for Me run on the device with Apple Intelligence, only where it is on; page text stays on the device. Browse for Me sends the search to DuckDuckGo or Bing, as any search does. Only messages you write to Plain Team go to Plain's AI, and only after you tap Allow. The Privacy Policy names the company.

PERMISSIONS
Asked only on use: camera, microphone or location when a website asks; the camera for a friend's code, a card or a chat photo; the microphone to dictate a search; Face ID for private tabs, hidden messages and saved cards; Local Network for Nearby.

ENCRYPTION
Only what iOS provides (CryptoKit, Security, URLSession). ITSAppUsesNonExemptEncryption is NO.
```

Every path above was checked against the code on 2026-12-07 and again on 2026-12-09 (`dev` ec890a58):
- the Messages button in the bar (`bar.messages`), on every layout, page and start screen alike, in private tabs and signed out too; the start screen also has a Messages shortcut beside Private Tab (owner, 2026-12-07);
- sign-in: Apple's button and "Continue with Email"; the address is sent with the arrow beside the field (VoiceOver "Send Code") or Return, and the code field sends itself at the sixth digit (`PassportSignInForm`);
- the missing-key screen reads "Looking for your messages" with "They arrive on their own with iCloud Keychain."; its Start Fresh asks once more (`MessagesWording`);
- Site Comments: the comment bubble in the address field on a page that has comments, and the "Comments" chip in the page sheet (More), in regular tabs only (`ControlRules+SiteComments`); on a wide screen with the tab sidebar, More is at the sidebar's foot;
- Listen to Page: a row of the page sheet on a page Reader can read; headphones in the field while it is on, with Stop Listening (`ControlRules+Listen`, `BrowserViewController+Listen`);
- a group's info has Report… and Leave Group, no Block (`MessagesService+UI`);
- the Passport is the user's picture in the Messages header;
- Delete Account is the Passport's last row;
- the chat's title opens its info, with Report and Block (`ConversationViewController`, `ChatInfoView`);
- People Nearby's Turn On is in Add Friends (`AddFriendsModel`); the composer offers the camera (`ChatComposerView`);
- the list row's menu has Report and Block;
- a comment's menu has "Block @user".

Sign-ups must stay open and under `max_accounts`, and the away switch off, while in review
(readiness B6).

### Export compliance

`ITSAppUsesNonExemptEncryption = NO` in `Plain/Info.plist`; every uploaded build reads
`usesNonExemptEncryption: false`, so App Store Connect asks nothing at submission.

- **Why NO.** Apple's table gives "no documentation required" for an app whose "encryption is
  limited to that within the Apple operating system". Plain's code imports only CryptoKit and
  Security for cryptography (ChaChaPoly, AES-GCM, HPKE of RFC 9180, Curve25519, HKDF, HMAC,
  SHA-2) and URLSession for TLS: no CommonCrypto, no crypto library, no algorithm written in the
  app (PlainKit has no remote package). Messages' protocol is Plain's own arrangement of those
  standard primitives, published in `docs/messages-protocol.md`; that is not a proprietary
  algorithm.
- **What is not certain.** Apple has published nothing on a protocol of one's own built from the
  operating system's primitives. `NO` is the defensible reading, not a ruling.
- **If App Store Connect or a reviewer asks:** "Yes, the app uses encryption: only the
  encryption within Apple's operating system (CryptoKit, Security, URLSession), standard
  algorithms, none proprietary; message encryption uses HPKE (RFC 9180) from CryptoKit." No
  documents.
- **Fallbacks, in order:** (1) answer as above; (2) if Apple wants the "standard algorithm not
  provided by the OS" row, set the key to YES, answer the questions, and take France out of
  availability the same day (minutes, the owner's click) while the French declaration (ANSSI) is
  filed; (3) the US side (annual self-classification, the open-source notice) is part of the
  lawyer's read and blocks nothing in review.
- If a crypto library is ever added: set the key to YES and answer the questions.

### Accessibility Nutrition Labels (drafts, Owner publishes)

Voluntary today. Two drafts exist (iPhone, iPad), not published, with only what the project has
checked: **Dark Interface**, **Larger Text** (the matrix's AX3 rows), **Reduced Motion**
(`Motion.prefersCrossfade`, the `17-motion` row). VoiceOver, Voice Control, Sufficient Contrast,
Differentiate Without Color, Captions and Audio Descriptions are No until someone runs Apple's
evaluation criteria over the common tasks. Publish from App Store Connect > Accessibility, or
`PATCH /v1/accessibilityDeclarations/<id>` with `publish: true`.

## Post View and the default-browser rule (decided 2026-12-09)

Owner: "Real page for outside links." A link that another app, a widget, Shortcuts, Spotlight or
Handoff hands to Plain loads its own page, on every platform; Post View stays for links met
inside Plain (a chat, a comment, a page, the address field). So the default-browser rule ("must
navigate directly to the specified destination and render the expected web content") holds with
nothing to explain, and the notes say only that links open their page. Decision and tests:
`docs/decisions.md`, "Post View: a link from outside loads its page".

## Screenshots

`scripts/store-shots.sh` makes them from real captures: `PlainUITests/Features/Store/StoreShotsTests`
launches Plain on the claimed set's devices, reset before use and shut down after (status bar 9:41,
light; status bar cleared and the Duo folded back Closed before shutdown) and `scripts/store-frame.swift`
frames each one on Paper with a New York headline from `scripts/store-shots.json`, one word on the
Coral underline (the intro's and plainbrowser.com's headline style). The pages are three made-up
sites in `scripts/store-site/sites` (a long read, a recipe, a front page; our own text and
drawn SVG pictures, under the reserved `.example` domain): `scripts/store-site/server.py` serves
them over TLS as an HTTP CONNECT proxy on the test Mac's loopback, Plain uses it through the
Debug-only `-PlainDemoProxy` (`WebEngine/DemoProxy.swift`), and a throwaway root certificate is
trusted by the capture simulator only, so the field shows a real host on a secure page. Messages
shows the `store` world (`-PlainMessagesDesign store`: made-up friends, no link cards, nothing
failed) and Add Friends the Passport's scripted `add-live` scene. No third-party sites, logos,
brands or real people appear.

| Set | Required | Size (px) | Simulator | API |
|---|---|---|---|---|
| iPhone 6.9" | Yes (one iPhone set is required; the smaller iPhones scale from it) | 1320x2868 portrait | iPhone 18 Pro Max | `APP_IPHONE_67` |
| iPad 13" | Yes (the app runs on iPad; 12.9" and 11" scale from it) | 2064x2752 portrait | iPad Pro 13-inch (M5) | `APP_IPAD_PRO_3GEN_129` |
| iPhone Duo | Optional now, required from April 2027; adds the "made for iPhone Duo" badge | inner 2853x2007 landscape | iPhone Duo, opened in Device Hub | Asset Library, `APP_SCREENSHOT` / `IPHONE_DUO_PROFILE` |

Uploaded 2026-12-21 (fourth pass, `scripts/store-shots.sh`, each image read before upload): iPhone
and iPad from build 2612202334's code, Duo from `dev` f5464e933, whose private start page keeps the
mark clear of the tab strip. They replace the third pass of 2026-12-09. iPhone 8, iPad 7,
Duo 8, in this order:

| # | Headline | iPhone 6.9" | iPad 13" | Duo inner |
|---|---|---|---|---|
| 1 | The web, *plainly*. | The long read | same | same |
| 2 | Blocks ads and *trackers*. | Intro's blocking step (sample page, "9 blocked") | same | same |
| 3 | Chat with *friends*, end-to-end encrypted. | Run club group chat | beside the long read (side pane) | same |
| 4 | The *article*, not the clutter. | Reader on the long read | Reader in a half-width side pane | same |
| 5 | *Messages*, right in your browser. | Messages list | beside the long read | same |
| 6 | Add friends by username or *nearby*. | Add Friends, requests and people nearby | (left out: a small sheet on an empty screen) | same as iPhone |
| 7 | Private tabs, kept out of *history*. | New private tab | same | same |
| 8 | Two pages, side by *side*. | (wide only) | long read + recipe split | same |
| 9 | Every tab, one *tap* away. | Tab switcher, recipe in front | (phone only) | (phone only) |

Known, from the app itself (not the frames): the Duo's Add Friends image ends inside the request's
card, above the Nearby list its headline names (the iPhone image shows it). The Add Friends
scene's card is a made-up `longwalk.example` page (it named a real trail site until 2026-12-09).
A capture can catch a page mid-load (one did on 2026-12-09: a blank first image): read every
framed PNG, and run `--only iphone` again when one is wrong.

- No plainbrowser.com page appears: its home page has "Android · Coming soon", and screenshots
  must not name other mobile platforms (Guideline 2.3.10).
- The Duo row opens the fold through Device Hub (`scripts/duo-fold.sh`), so it needs a test Mac
  with Accessibility access for `sshd` (test Mac 1 worked on 2026-12-07). Its inner capture comes in
  the panel's portrait axes and is turned to landscape before framing.
- Regenerate: `~/.claude/scripts/plain-remote.zsh mac2 store-listing 'scripts/store-shots.sh'`
  (or `--only iphone,ipad` / `--only duo` on a host with Device Hub access), pull
  `build/store-shots`, read every framed PNG, then `set -a; source scripts/local.env; set +a;
  node scripts/store-upload.mjs build/store-shots/framed` (`--dry-run` first). Each set is
  replaced, never added to.

**App Preview video (recommended, not made).** One 15 to 30 second preview for the 6.9" set
(886x1920 for Duo, 1290x2796 or similar for iPhone; App Store Connect Help, "App preview
specifications"): the address bar's search, a swipe between tabs, the switcher's zoom, the
private lock, a message arriving. Motion is Plain's strength and a still can't show it. Optional.

## Header and search results (creative assets)

New on 2026-10-05 (developer news `ljpl7kyn`, "Showcase your apps with new assets on the App
Store"): optional images or videos for the **product page header** and **search results**, shown
on iOS 27 and iPadOS 27 and later. App Store Connect: the version page > Product Page Information >
**Header and Search Results** tab, or the **Asset Library**. Without a search results asset, search
shows In-App Events, app previews and screenshots, as before.

Sources (read 2026-12-07): App Store Connect Help "Manage your App Store assets" and "Creative
assets specifications"; "App Store asset best practices" (developer.apple.com/app-store/asset-best-practices)
and its Photoshop templates; the App Store Connect OpenAPI spec 4.6.1 and the live
`GET /v1/appAssetLibraryRefData` for these two placements.

| | Header | Search results | Universal (either or both) |
|---|---|---|---|
| Aspect, size (px) | 21:9, exactly 3840x1646 | 3:2, 1920x1280 to 3840x2560 | 16:9, exactly 5244x2950 |
| Art safe area (w x h at x, y) | 1646x661 at 1097, 493 (centered) | max 2168x1030 at 836, 765 (centered) | 1402x962 at 1921, 660 |
| Image files | PNG | PNG or JPEG | PNG |
| Video | 3840x1646, 30 or 60 fps, 5-30 s, .mov/.m4v/.mp4, muted by default (people can unmute), loops | 3:2 as above, 30 or 60 fps, 5-30 s, muted, can't be unmuted, loops | images only |
| API spec id (shortName) | `i3840x1646a0` | `i3x2w1920~3840a0` | `i5244x2950a0` |
| Max file size | 500 MB | 500 MB | 500 MB |

- **No alpha** (`alphaAllowed: false`). One asset per placement per localization (API: placement
  group `DEFAULT_PROFILE`, `maxCount: 1`). No separate dark, iPhone or iPad variant exists: one image
  serves Light and Dark Mode, every device and orientation, cropped toward the safe area. App
  Store Connect's Preview shows each case.
- **Universal:** one 16:9 asset can fill both slots ("Use header asset in search results"); a
  dedicated header and search asset can't be shared.
- **Content rules** (best practices): key art and all text inside the safe area, atmosphere
  across the full canvas; one clear idea; text a short phrase that enhances the picture, legible,
  **localized for every language the app supports**; no prices, discounts, website URLs,
  copyright symbols, unverifiable claims, Apple recognitions, or other platforms' logos; 4+
  content even for a 16+ app. Header: brand, for a first-time visitor. Search: "state the
  obvious", show the firsthand experience.
- **Review:** reviewed with the version it is placed on (or alone, as a standalone Asset Library
  submission, against the latest version); goes live when that version is released. On a live
  version, an approved asset can be swapped in without a new version.
- Roles: Account Holder, Admin, App Manager or Marketing.

**What Plain has (Done, API, 2026-12-07).** Two dedicated assets, made by
`scripts/store-creative.swift` (copy in `scripts/store-creative.json`), read in full and through
one Codex design round:

| Placement | File | Design | Image / placement id | State |
|---|---|---|---|---|
| Header | `header.png` 3840x1646 | The mark's dawn, full bleed: the sky from night violet to peach, the sun just risen over the deep-blue planet's thin mint rim; "The web, *plainly*." in New York on Paper, Coral underline | `40c00019-7ace-8d55-803b-90f173291268` / `cbc00019-7ace-8d55-8f29-33c96dafc53c` | image `PREPARE_FOR_SUBMISSION` (processed, spec `i3840x1646a0`), placement `ACTIVE` on 1.0 en-US |
| Search results | `search.png` 3840x2560 | Paper; "Browse without the *clutter*." in ink; the Duo's inner screen on the long read, from the tab strip down (the page title in the tab, then the page), in the safe area, dissolving into the paper below it | `f8c00019-7ace-8d55-801a-05c424e327e5` / `0bc00019-7ace-8d55-8f1a-00bfce74ca5d` | image `PREPARE_FOR_SUBMISSION` (processed, spec `i3x2w1920~3840a0`), placement `ACTIVE` on 1.0 en-US |

- No website text and no screen chrome: the capture's toolbar row is cut off
  (`captureTop` in `scripts/store-creative.json`), so neither the field's host
  (`longwalk.example`, which reads as a URL under Apple's rule) nor the Duo inner screen's status
  time and Wi-Fi ring show. The tab strip carries the page title. Replaced the first search
  asset (which showed the toolbar) the same day; that image was never submitted and is deleted.
- Regenerate: `scripts/store-shots.sh --only duo` on a host with Device Hub access, then
  `swift scripts/store-creative.swift build/store-creative/creative build/store-shots/raw/duo/store-1-browse-turned.png --guides`
  (`--guides` also writes `*-guides.png` with the safe area drawn, for review only). With a new
  capture, set `captureTop` again (the line under the field, above the tab strip). Read both, then
  `node scripts/store-upload.mjs build/store-creative creative --dry-run` and without `--dry-run`.
  Only the files present are uploaded; each placement is replaced, and the old image is archived
  if approved or deleted if never submitted (Apple allows nothing else).

## Other product page items, empty on purpose

| Item | State | Why |
|---|---|---|
| App Preview video | none | Optional. Recommended (see Screenshots); needs a recorded run of the app. |
| In-App Events | none | Optional; Plain has no events. Event card 16:9 (1920x1080 to 3840x2160), details 9:16. |
| Custom product pages, product page tests | none | Optional marketing tools. |
| What's New | empty | Not editable on a first version. |
| Privacy Choices URL | none | Optional; Plain has no privacy choices page beyond the policy. |
| Accessibility URL (app) | none | Optional, goes with Accessibility Nutrition Labels; plainbrowser.com has no accessibility page (`/accessibility` answers 404). |
| Demo account | none | Owner decision (above). |
| App Privacy, DSA trader status | web UI only | Owner items 3 and 4. |

## The 1.0 build

1. **Build and attach.** On the owner's Mac, in a clean checkout of `dev` at the pushed head
   (after `check.sh --merge` is green for it):

   ```
   scripts/testflight.sh <notes-file> --app-store --dry-run
   scripts/testflight.sh <notes-file> --app-store
   ```

   The dry run names the version, the build it has now and the group, with read-only calls. The
   real run archives Release, uploads, waits for `VALID`, checks the build's version is the ASC
   version's (`1.0`, from `project.yml`), puts the build on the App Store version in place of the
   old one (`PATCH /v1/appStoreVersions/<id>/relationships/build`), reads it back, and only then
   goes on with TestFlight (notes, Beta App Review, the group). It refuses when the version is
   not open for edits. It never submits and never releases.
   - **Build number:** the default `yyMMddHHmm`, as always; nothing to pass. It only has to be
     new for version 1.0.
   - **TestFlight and 1.0.** 1.0 is a new TestFlight version, so its first build waits for a
     full Beta App Review before the Public Beta group gets it (builds of a known version pass at
     once). The script waits 2 hours, then stops with "rerun with `--skip-upload --build N`";
     the App Store version already has the build by then, so nothing is lost. Later builds of
     1.0 pass at once.
   - **If it stops after the upload:** `scripts/testflight.sh <notes-file> --app-store
     --skip-upload --build N` attaches build N again (harmless when it is already there).
   - **After 1.0 is approved,** App Store Connect takes no more builds of 1.0 or lower: set
     `MARKETING_VERSION` to the next version (`docs/workflow.md`, "Branches") before the next
     TestFlight build (`docs/development.md`, TestFlight).
2. Export compliance: no question appears (`ITSAppUsesNonExemptEncryption = NO`). If it does
   appear: "Uses encryption: Yes, only encryption within Apple's operating system; exempt", no documents.
3. **App Review Information** (lead, by API or in the web UI): the notes below with the code
   pasted, the Password, and the demo video as the attachment (`docs/app-review-guide.md`,
   "The lead's order", step 4). Then the review accounts: the reset and setup of "Prove the
   reviewer path", step 8, last, so the reviewer starts with no keys and gets the hello.
4. **Owner:** App Store Connect > Plain > iOS App 1.0. Check the build is the new one, then
   **Add for Review** and **Submit to App Review**. Release is manual: after approval, press
   **Release This Version**. Nobody but the owner presses these.

## Lead-only checks before Submit

None of these can be done from the repo. Each is read-only unless it says otherwise.

1. **CloudKit production schema.** An App Store build reads only the Production environment;
   if the schema was never deployed there, sync fails with no message. One of:
   - CloudKit Console > `iCloud.dev.abrahamgonzalez.plainbrowser` > Production > Schema > Record
     Types: the eight types of `docs/cloudkit-schema.ckdb` (Device, Favorite, FavoritesOrder,
     HistoryClear, HistoryPage, Package, Profile, ReadingItem) and CloudKit's own Users, each with
     the file's fields (Package: 15 with the six system fields). If one is missing: put it in
     Development first (Schema > Import Schema with the file, or a new record type by hand), check
     it there, then Development > Deploy Schema Changes (a write; additive). A type missing in
     Production drops that kind's records with no message (docs/decisions.md, "iCloud sync").
   - `xcrun cktool export-schema --team-id R2PVQ496X7 --container-id
     iCloud.dev.abrahamgonzalez.plainbrowser --environment production`, the same with
     `development`, and `diff` (needs a CloudKit management token: `xcrun cktool save-token`).
   - Two TestFlight installs on one Apple Account: a new favorite on one appears on the other
     within a minute (TestFlight uses Production).
2. **Production for review** (state read on 2026-12-09: `docs/app-review-guide.md`, "The lead's
   order"). From a directory linked to `plainbrowser-prod` / `plain-server`:
   - `railway ssh -- ./plain-server review status`: both accounts, `friends true`, a `greeting` line
     and no `plain team` problem line (the full path is "Prove the reviewer path", below).
   - `railway ssh -- ./plain-server status`: `readyz: ok`, every job recent.
   - `railway ssh -- ./plain-server moderators add @<owner's handle>` (a write; item 8), then a
     test report from another account must push the owner's phone.
   - Plain Team: `railway ssh --service plain-server -- ./plain-server team status` shows
     `@plain.team`, assist `on`, a device signed in, no watchdog problem. The old `-review` bot on
     test Mac 2 is not used and must not run against production.
   - Last, after the build is attached: the reset and setup of "Prove the reviewer path", step 8.
   - The word filter: as `@plain.review` before that reset, post a word from
     `server/internal/wordlist/blocked-words.txt` on plainbrowser.com's comments: refused.
3. **Prove the reviewer path (before Submit).** Run against production, in order, with the
   release candidate build. Use the spare test iPhone, never the owner's Duo. Never print the
   sign-in code. Design and facts: `docs/app-review-guide.md`, "The review accounts". Deploy the
   current `plain-server` first (step 2's `greeting` line is new); no migration.
   1. `railway ssh --service plain-server -- ./plain-server team status`. Check: the account is
      `@plain.team`, assist `on`, a device signed in, no watchdog problem.
   2. `railway ssh --service plain-server -- ./plain-server review status`. Check: `friends  true`,
      a `greeting` line, and NO `plain team  PLAIN_TEAM_ACCOUNT ...` line (if one shows, stop:
      nobody greets, or the reviewer's friend is not the bot). If it says `greeting none, and never
      will be`, the reviewer's keys are older than Plain Team: only step 3 fixes that, because the
      server greets only a first identity.
   3. Reset: `scripts/review-account.sh reset`, then `railway ssh --service plain-server --
      ./plain-server review setup`. Check `review status`: reviewer `no keys yet`, `friends  true`,
      `greeting none yet`.
   4. On the test iPhone: Messages, Continue with Email, the review address, the fixed code. Check:
      within about 15 seconds Plain Team says hello; `review status` shows `greeting done` and
      `keys published`.
   5. Write to Plain Team. Check: the card "Answer with Plain's AI?" shows. Not Now gives an
      automatic answer. Ask again, Allow, and an AI answer comes.
   6. Open plainbrowser.com/support, Comments. Check: a comment by `@plain.team` is there and its
      card shows Message, not Add. If there is none (the old bot's comments may have gone with
      its account), post one from Plain Team, or take that sentence out of the notes.
   7. Report one Plain Team message and check it reaches the moderation queue. Do not block Plain
      Team on this account: a block ends the greeting for good.
   8. Last, right before Submit: step 3 again (reset and setup), and do not sign in after it.
      Check `review status`: `no keys yet`, `friends  true`, `greeting none yet`.
4. **A fresh install of the 1.0 Release build**, on an iPhone and an iPad simulator (through the
   job queue) or the test iPhone, each from a deleted app:
   - Airplane mode: launch, the intro, Skip, Not Now, Not Now, type an address (the error page, no crash); turn the
     network on, reload.
   - No Apple Account on the device: browse, add a favorite, open Messages (sign-in shows).
   - Deny camera, microphone, location, notifications and Local Network when asked, then use each
     feature again: a site's camera prompt, Scan Code, dictation, Nearby's Turn On.
   - Open a `.vcf` link and tap Done, an `.ics` link and tap Add, a `.pkpass`: the system sheet,
     no prompt, no crash (the contact sheet runs with no contacts usage string; not verifiable
     from the repo).
   - Sign in with Apple once: the name field is filled.
   - iPad: sign in with the review account, More > Share, the tab switcher's Close All, a chat's
     Mute, Report on a message, Downloads > Share. Every sheet has an anchor in code (read
     2026-12-09); this is the run that proves it.
   - On the archive: `codesign -d --entitlements :- Plain.app` shows `aps-environment`
     `production` and `com.apple.developer.web-browser`; `plutil -p Plain.app/Info.plist` shows
     none of the usage strings a browser must not have.
5. **Public pages a reviewer can reach.**
   - plainbrowser.com's home page said "Android · Coming soon". The line was removed and the site
     deployed on 2026-12-20 (readiness B6). Guideline 2.3.10 covers the app and its metadata, not a
     linked site, so it was low risk. The notes send the reviewer to `plainbrowser.com/support`.
   - The home page's "Get it on iPhone" button follows production's `GET_PLAIN_URL` (the
     TestFlight public link today). On release day set it to
     `https://apps.apple.com/app/id6839659861` (`docs/messages-prod-deploy.md`).
   - `README.md` said "in public beta on TestFlight" (About > Source Code leads there): reworded
     on this branch.

## Field by field: what the lead pastes in App Store Connect

App Store Connect > Plain > iOS App 1.0. The API set the text fields on 2026-12-09 (read-back in
`build/store-1-0-proof/asc/`); check each against this doc rather than retyping.

| Where | Field | Value |
|---|---|---|
| Version page | Promotional Text, Description, Keywords, Support URL, Marketing URL | As in "Version 1.0 (en-US)" above; set by API |
| Version page | Screenshots | iPhone 6.9" 8, iPad 13" 7, iPhone Duo 8, replaced 2026-12-09 from `dev` (see "Audit of 2026-12-09") |
| Version page | Build | The 1.0 build `scripts/testflight.sh --app-store` attached; never `2612070846` |
| App Review Information | Sign-in required | On |
| App Review Information | User name | `scripts/review-account.sh address` (already set; check it) |
| App Review Information | Password | `scripts/review-account.sh code` copies it; paste. **Empty today** |
| App Review Information | Contact | Already set (4 of 4) |
| App Review Information | Notes | The block in "App Review information"; set by API with the placeholder. Replace `<paste at submission>` with the same code |
| App Review Information | Attachment | `~/plainbrowser/build/review-video/plain-review-demo-v3.mp4` (none attached today). It does not show Listen to Page on the lock screen; a v4 with that clip would answer a 2.5.4 question before it is asked |
| Version Release | Release | Manually release this version (set) |
| App Privacy | Data types | Done 2026-12-20: 12 types, with Browsing History and Search History, not linked (item 3) |

## Audit of 2026-12-09

Against `dev` ec890a58 (the day's merges: Listen to Page, Add to Home Screen, the simpler page
sheet, pop-up notice, group photo and read faces, share-sheet saves, hidden messages, calendar,
contact and 3D files, clean links, inline completion). Proof: `build/store-1-0-proof/`.

**Wrong, and fixed on `store-1-0`:**

| What | Was | Now |
|---|---|---|
| Review notes in App Store Connect | Sent the reviewer to a start-screen Messages button, had no background-audio block, promised background video | Rewritten: the bar's button, the arrow after the address, Listen to Page with a named article, video pauses outside Picture in Picture, AI, 1.2 answers, the notification limit |
| Post View for a link from outside Plain | The platform's embed in the page's place | The post's own page (owner, 2026-12-09); Post View stays for links met inside Plain |
| "Update Plain" (`FixedChoices.passportUpdateURLs`) | Opened TestFlight in every build | The App Store page for every install: App Review's install can't be told from TestFlight's (A10, 2026-12-20) |
| Version | `0.1.0` | `1.0` |
| Description | "never the pages you visit"; no Listen to Page; private lock with no exception; "on your phone" | "never the page you are on"; Listen to Page; "(unless one is playing sound or video)"; "on your device" |
| Privacy manifest | 8 types | 11: Browsing History and Search History (summary reports) and Other Diagnostic Data, not linked |
| Camera usage string | No group photo | Names a group's photo |
| iPad wording | "iPhone" or "your phone" in 8 strings and 2 usage strings | Device-neutral, or the device's own word (`DeviceWord`) |
| Screenshot scene (Add Friends) | A request's card named a real trail site | A made-up `.example` page |
| The gate | Entitlement blocks 1.0 in five docs | First update, in all of them |
| Ops commands in docs | `railway ssh -- plain-server …` (not found on the container) | `./plain-server` |
| `scripts/testflight.sh` | TestFlight only | `--app-store` attaches the build to the version and reads it back |

**Checked, nothing to change:** every `NS…UsageDescription` is used and none a browser must not
have is present; calendar, contact, Wallet and 3D files use the system's sheets (no usage
string); required-reason APIs (no disk-space or keyboard API; `PrivacyManifestTests`); the signed
entitlements of build `2612091029` as App Store Connect reports them (`web-browser`,
`aps-environment production`, Sign in with Apple, no filtering entitlement); age rating answers;
Sign in with Apple beside email sign-in; Delete Account as the Passport's last row
(`delete_flow_test.go`, `PassportFlowTests`; the server job of CI is green at 4984374b); the
AGPL line and Source Code link in Settings > About (the repo is public); the update intro never
follows onboarding on a first install (`UpdateIntroGate.onboardingFinished`); every action sheet
and share sheet has a popover anchor; no analytics or third-party SDK; group photos, group names
and read receipts are end-to-end encrypted, and no feature of the day adds a server data type
except the summary report.

**iPad (it is in the target, so it is reviewed):**

- Wording: no string says "iPhone" on an iPad any more (table above).
- Popovers: all 5 action sheets and 8 share sheets set a source view or item, with a fallback
  where the first choice can be missing (read in code; list in
  `build/store-1-0-proof/review-risk-audit.md`, row 4.5).
- Run on iPad simulators through the queue: the Wide plan on an iPad Pro 13-inch, every test
  passing (16 of them only on a second, quiet Mac: the first ran under a load average over 120
  and stalled); the package tests for FeatureUI and SystemIntegration on an iPad (462 passed);
  the matrix rows `ipad-mini` and `ipad-pro-land` with the iPad and page-sheet captures (12 of
  13 tests each; `MoreMenuCaptureTests.testCaptureMoreMenu1Pages` ran out of its 5 minutes in
  an idle wait on both, after its screens were taken). The sheets were read: the page sheet as
  a popover with Comments and Listen to Page, Listen's controls, Site Settings, the intro. No
  crash report on either test Mac.
- **Not exercised on an iPad at run time:** the share sheets, Close All, a chat's Mute, Report,
  and signing in with the review account. The phone's UI tests for them do not find their
  controls in the iPad's layout (they fail on their own assumptions, not on a crash), and the
  review account must not be touched from here. They are in "Lead-only checks", 4.
- Worth a look by the design lead: the first intro screen in landscape on the 13-inch iPad
  (`build/store-1-0-proof/matrix-ipad/sheets/focus-20-intro.png`).
- Verdict: nothing found that breaks on iPad. Shipping iPhone-only is not needed on this
  evidence; the lead's fresh-install pass on an iPad is still the proof for the sheets.

**New features and the server's data:** group photo and name, group read faces, typing, hidden
messages and Hide Media: no new type (encrypted; the server sees sizes and timing it already
saw). Share-sheet saves, pop-ups, inline completion, clean links, Listen to Page, Add to Home
Screen, tappable details, file sheets, Post View: nothing goes to Plain's server. Summary report:
Browsing History and Search History, not linked (item 3).

## Read back on 2026-12-07

Every field above was read back through the API after it was set:

- App: name "Plain: Web Browser", content rights `USES_THIRD_PARTY_CONTENT`, locale en-US.
- App info (en-US): subtitle "Fast, calm, private browsing", privacy policy URL set; categories
  `UTILITIES`, `PRODUCTIVITY`.
- Age rating declaration: Yes only for Messaging and Chat, Social Media, Unrestricted Web Access,
  User-Generated Content; every other answer No or None; computed `SEVENTEEN_PLUS` (see the table).
- Version 1.0: Prepare for Submission, copyright "2026 Abraham Gonzalez", release `MANUAL`.
- Version localization: description (1,981 characters), keywords, promotional text, support and
  marketing URLs as above; What's New empty (not editable on a first version).
- App Review detail: contact set (4 of 4 fields), demo account not required (yet), notes (1,499 characters).
- Price: Free (USD 0.0 base). Availability: 174 of 175 territories, new territories automatic.
- Accessibility declarations: iPhone and iPad, both `DRAFT`.
- Screenshots: iPhone 6.9" 8, iPad 13" 7, iPhone Duo 8 (second pass).
- Creative assets (read back later the same day): header and search results placed, as above;
  no app previews, In-App Events or custom product pages.
- Build on the version, as read later the same day: `2612070846`. This work never changes it;
  nothing was submitted, released or changed in TestFlight.

## Plain Team (2026-12-09, lane team-friend-design)

What changes in App Store Connect when the Plain Team build ships (design: `docs/research/team-friend-design.md` §10.6 to §10.8, §19, §20; owner decisions at its top). The sections above describe what is set for the current submission; apply these replacements only with the build that has Plain Team.

- **Legal gates first (design §10.7):** for the provider the eval chose, a signed DPA, its real retention (with any abuse-log exception), its EU transfer basis, and the GDPR Article 8 basis for 13 to 15 year olds in the EU, written into the policy. Then `{PROVIDER}` and `{N}` are filled in both policy copies (`docs/privacy.md`, `server/internal/web/privacy.md`) and in the review notes below, and the server is deployed with them; the consent card's provider name and days (`TeamProviders` in `FeatureUI/Messages/Team/TeamChat.swift`) say the same; the provider account is the paid tier whose terms the policy states (§4.6).
- **App Privacy** (item 3): add **User Content > Customer Support** ("Data generated by the user during a customer support request"): Linked to the user, App Functionality, not tracking (Send to Abe, and messages written to Plain Team from an older build); take Customer Support out of "Leave unticked". Change the table's rows to:
  - Emails or Text Messages: "Messages a user picks for a report (with the context shown, kept 90 days), and messages written to Plain Team from an older version of Plain; other chats are end-to-end encrypted".
  - Other User Content: "Site Comments (public), likes, a report's note, and the questions a user agrees to send to Plain Team for answers with AI (shared with {PROVIDER})".
  - Customer Support: "Send to Abe reports, read by Plain's owner so he can reply".
  `Plain/PrivacyInfo.xcprivacy` already has these. Publish App Privacy again.
- **Description, MESSAGES paragraph, second sentence:** "What you send is end-to-end encrypted: only the devices in the conversation can read it, and Plain's server can't, except when you report a message or write to Plain Team (Plain's built-in help)."
- **Review notes:** done. The block under "App Review notes" above has the final words for MESSAGES, SITE COMMENTS and AI (owner-approved 2026-12-20): Plain Team is Plain's help chat, answered by Plain's AI after the person taps Allow on a card, and automatically from the help pages after Not Now. The older drafts that stood here (a PLAIN TEAM paragraph, "No page text goes to any AI service") are gone.
