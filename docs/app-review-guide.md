# App Review guide

What an App Store submission of Plain needs: the listing, the answers in App Store Connect, the notes for the
reviewer, the review accounts, and the checks before Submit. The release process is in `AGENTS.md`, "Git"; the build is
in `docs/development.md`, "App Store build".

App: `6839659861`, bundle `dev.abrahamgonzalez.plainbrowser`, primary language en-US. **Nobody submits or releases but
the owner.** Release is manual: approval never publishes by itself.

## Order of a submission

1. The server first: production runs the server the build needs (`docs/messages-prod-deploy.md` §9). A closed backend
   is the surest rejection (2.1(a)).
2. The App Store build, started by hand on `release/<version>`, and put on the version in App Store Connect.
3. The version's texts, screenshots and notes ("The listing", "The review notes"), and App Privacy if a data type changed.
4. "Checks before Submit", on that build and on production.
5. The reset of the review account, last ("The review accounts"). Nobody signs in with it after that.
6. The owner checks the build number and presses **Add for Review** and **Submit to App Review**.
7. During review: "While it is in review". After approval the owner presses **Release This Version**. Then follow
   `AGENTS.md`, "Git", step 5.

A version that is approved takes no more builds of its number or a lower one. Apple says 90 % of submissions are
reviewed within 48 hours; plan for a week.

## Top risks

1. **The reviewer can't sign in (2.1(a)).** The code stands in the Password field, and the notes say that no email
   arrives. An app with a fixed code was once rejected as "unable to receive verification code by email".
2. **User-generated content (1.2).** Messages and Site Comments need a filter, Report with timely answers, Block and a
   published contact. Messages are end-to-end encrypted, so the server cannot filter them. Apple has approved such
   messengers, but no rule exempts them. The notes explain what stands in: a request carries one message until it is
   accepted, and sending is limited.
3. **The backend is off or closed.** Sign-ups open and under `max_accounts`, the away switch off, the review variables
   set, Plain Team answering.
4. **The privacy label doesn't match the app (5.1.1, 5.1.2).** It is published by hand on the web.
5. **The consent card names no processor (5.1.2(i)).** Plain Team's card asks "Answer with Plain's AI?" before anything
   leaves the phone, and links the policy, which names the company and how long it keeps the questions. If review still
   asks for the name on the card, that is the owner's call.
6. **iPad.** The app is reviewed there too: walk the notes on an iPad.
7. **Default browser (2.5.6).** A link from outside Plain loads its own page. Post View is only for links met inside
   Plain (`docs/decisions.md`, "Post View: a link from outside loads its page").
8. **Two reviewers, one account.** A second reviewer on another Apple Account sees "Looking for your messages" and taps
   Start Fresh, as the notes say. They get no second hello from Plain Team. If a rejection names this, add a second account.
9. **People Nearby needs two devices.** The notes say so.

## How Plain meets the rules

| Rule | How |
|---|---|
| 1.2 filter | Site Comments: a word list, a link filter, duplicate and rate limits, reports that hide a comment until a person decides (`docs/messages-moderation.md` §5.5). Messages: the request gate, declined requests that stop a person, send limits, Block |
| 1.2 report | Someone else's message, a comment, a reaction, a group and its members, a friend request, a person nearby, Plain Team's answers. A push and an email tell the owner; a report still open after 20 hours is sent again |
| 1.2 act | Every report is read and acted on within 24 hours (the terms promise it): `docs/moderation-cli.md` |
| 1.2 block | The same menus. Content stops both ways at the server |
| 1.2 contact and terms | `/support`, Settings › About › Support, the ban notice. `/terms` bars objectionable content and abusive users, and signing in agrees to it |
| 2.3.10 | No other platform in the listing or the screenshots |
| 2.5.1 | Public API only. Private selectors for tests are inside `#if DEBUG`. Wallet passes, calendar files and contact cards load their framework by name on first use: a scan sees `dlopen` |
| 2.5.4 background modes | `audio`: a page's sound and Listen to Page, both started by the person. `remote-notification` and `fetch`: iCloud sync and Messages |
| 2.5.5 | Servers are reached by name; no IP address in the app |
| 2.5.6 and the default-browser rules | `WKWebView` only; http and https in `CFBundleURLTypes`; a launch opens on the address field; pages load with nothing injected; no Universal Links; none of the usage strings that bar a browser (photo library, always-on location, Bluetooth, HomeKit, Health). The entitlement is on the App Store bundle id alone |
| 2.5.19 | No hidden features. Launch arguments for tests cannot be reached from an App Store install |
| 3.1 | No purchases |
| 4.5.3 Live Activities | See "Countdowns on the Lock Screen" |
| 4.5.4 push | Asked after sign-up, never required, never marketing; the content is encrypted |
| 4.8 | Plain's own email sign-in and Sign in with Apple. No third-party login |
| 5.1.1(ii) | Every permission is asked on use, and its text names the feature. Denied, only that action is missing |
| 5.1.1(v) | Browsing needs no account. Delete Account is the last row of the Passport; it deletes the data on the server and revokes Sign in with Apple |
| Encryption | `ITSAppUsesNonExemptEncryption = NO`: see "Export compliance" |

Music and lists: the intro's music is credited in Settings › About. EasyList is bundled under its GPL-3.0 option and
autoconsent under MPL-2.0 (`docs/decisions.md`). App Review does not check that, a rights holder could.

## Countdowns on the Lock Screen

Guideline 4.5.3 bars spam through Live Activities. A friend's countdown starts a card on the recipients' Lock Screens.
If review asks:

- It comes only from people you accepted, in chats you did not mute, with no block either way.
- The card's start is the only alert. The message's own notification arrives passive.
- The server limits it, whatever a changed app sends: one running countdown per chat and sender, 2 at once per sender,
  6 starts an hour on one phone, 1 minute to 4 hours, 3 extensions of 5 minutes. A card ends 15 minutes after zero, and
  within 8 hours in every case.
- Can't on the card ends it on that phone. Mute, Block and iOS's own Live Activities switch stop the rest.
- The push holds a random-looking key and the end time. The words are filled in on the phone.

## Notifications: what App Review sees

Apple refused the filtering entitlement, so the extension must show every push it gets. A notification on screen stays
there when its message is unsent or edited, and reading on one device doesn't clear another. The notes say so. Plain Team
never unsends or edits, so a reviewer sees it only with two devices. If the entitlement ever comes:
`docs/messages-followups.md` §1.

## The listing

Set by the API or on the web, and read back before Submit.

| Field | Value |
|---|---|
| Name | Plain: Web Browser ("Plain" and "Plain Browser" are taken by other accounts) |
| Subtitle | Fast, calm, private browsing |
| Categories | Utilities, then Productivity |
| Content rights | Contains third-party content, with the rights to it |
| URLs | Privacy `https://plainbrowser.com/privacy`, Support `https://plainbrowser.com/support`, Marketing `https://plainbrowser.com` |
| Price and availability | Free. Every storefront but China mainland, which needs an ICP filing number |
| Promotional text | A fast, quiet browser. Plain blocks known ads, trackers and cookie banners on every site, and Messages lets you chat with friends, end-to-end encrypted. |
| Keywords | `ad blocker,private,reader,tabs,tracker,privacy,encrypted,chat,messages,duo,split view,dark mode` |
| Copyright | 2026 Abraham Gonzalez |
| What's New | Each version's own, from the version after 1.0 on |

The base description. Every line must stay true to the code and the privacy policy:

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

What the words rest on: blocking says "known", because lists promise nothing more. "End-to-end encrypted" covers what is
sent in Messages, not Site Comments, which are public; the server still sees usernames, membership and timing. Besides a
report, a message written to Plain Team from an old build can be read by Plain, so a new text should name Plain Team too.
A summary report, which the person sends by choice, is the one thing that carries a page's address to Plain's server.

### Age rating answers

Unrestricted Web Access, User-Generated Content, Messaging and Chat, and Social Media: **Yes**. Everything else,
including Shared Location, Dating, Parental Controls and Age Assurance: **No**. Every content descriptor: **None**. The
rating is 16+ from Unrestricted Web Access alone. Texas, Utah and Louisiana have age laws of their own: whether Plain
must use Apple's Declared Age Range API is a question for the lawyer, not an App Review check.

### App Privacy

On the web only; publish again whenever a type changes. No tracking, no advertising, no analytics: every type is used
for App Functionality only. The answers repeat `Plain/PrivacyInfo.xcprivacy`.

| Type | Linked | What |
|---|---|---|
| Email Address | Yes | Sign-in codes; deleted with the account |
| Name | Yes | A friend's name in a mention in a Site Comment, and in a report on a person nearby. The profile's name is encrypted |
| User ID | Yes | Account id and username |
| Device ID | Yes | Each device's push token and public keys |
| Emails or Text Messages | Yes | The messages a person picks for a report (kept 90 days), and messages to Plain Team from an old build |
| Photos or Videos | Yes | A link card's picture inside a reported message |
| Other User Content | Yes | Site Comments, likes, a report's note, questions sent to Plain Team's AI, a claimed site |
| Customer Support | Yes | Send to Abe reports |
| Contacts | Yes | Who is in which conversation, and blocks. Plain never reads the address book |
| Product Interaction | Yes | Likes, each chat's last read message, posting limits |
| Browsing History, Search History | **No** | Only in a summary report the person sends: the page's address without its query, or the search |
| Other Diagnostic Data | **No** | The server's request log: route, status, duration, an error code |

Not collected: health, location, purchases, contacts from the phone, crash and performance data. Payment Info is No:
saved cards stay in the device's Keychain. Audio is No.

### Privacy manifests

The app and its three extensions each have a `PrivacyInfo.xcprivacy`; App Store Connect refuses an upload without one.
`PrivacyManifestTests` scans the sources each target links and fails when a required-reason call has no reason. It does not
check that the reason fits: read a new one against Apple's list.

| Target | Required-reason APIs and reasons |
|---|---|
| Plain | UserDefaults `CA92.1`; File timestamp `C617.1` (own and App Group files), `3B52.1` (a file picked for import); System boot time `35F9.1` (the intro music's clock, Nearby's timers); Active keyboards `54BD.1` (the reaction field opens the emoji keyboard); Disk space `E174.1` (room for an open chat's large videos before they load by themselves) |
| PlainNotifications | UserDefaults `CA92.1`; File timestamp `C617.1`; Disk space `E174.1` (through Messages) |
| PlainShare | UserDefaults `CA92.1`; File timestamp `C617.1`; Disk space `E174.1` (through Messages) |
| PlainWidgets | UserDefaults `CA92.1` |

### Export compliance

`ITSAppUsesNonExemptEncryption = NO`, so App Store Connect asks nothing. Apple's table asks for no documents when an
app's encryption is "limited to that within the Apple operating system". Plain's code uses CryptoKit, Security and
URLSession only: no crypto library, no algorithm of its own. Messages' protocol is an arrangement of those standard
parts, published in `docs/messages-protocol.md`. Apple has ruled on no such case, so `NO` is a defensible reading, not a
ruling.

If Apple asks: "Yes, the app uses encryption: only the encryption within Apple's operating system (CryptoKit, Security,
URLSession), standard algorithms, none proprietary; message encryption uses HPKE (RFC 9180) from CryptoKit." If Apple
wants the other row: set the key to YES, answer the questions, and take France out of availability until its declaration
is filed. If a crypto library is ever added, the key becomes YES.

### Accessibility labels

Voluntary. Two drafts exist (iPhone, iPad) with what the project has checked: Dark Interface, Larger Text, Reduced
Motion. The rest stays No until somebody runs Apple's criteria. The owner publishes them.

## Screenshots

`scripts/store-shots.sh` makes them from real captures and frames each on Paper with a headline from
`scripts/store-shots.json`, one word on the Coral underline. The pages are made-up sites
(`scripts/store-site`, under the reserved `.example` domain), and the people in Messages are made up. No third-party site,
logo or real person appears, and no plainbrowser.com page.

| Set | Needed | Size (px) | Simulator |
|---|---|---|---|
| iPhone 6.9" | Yes; the smaller iPhones scale from it | 1320x2868 | iPhone 18 Pro Max |
| iPad 13" | Yes | 2064x2752 | iPad Pro 13-inch (M5) |
| iPhone Duo | From April 2027; adds the "made for iPhone Duo" badge | inner 2853x2007 | iPhone Duo, opened in Device Hub |

- Make them: `~/.claude/scripts/plain-remote.zsh mac2 store-listing 'scripts/store-shots.sh'`, or
  `--only iphone,ipad` and `--only duo`. The Duo row needs a Mac that can drive Device Hub.
- Read every framed PNG: a capture can catch a page mid-load.
- Upload: `set -a; source scripts/local.env; set +a; node scripts/store-upload.mjs build/store-shots/framed`, with
  `--dry-run` first. Each set is replaced, never added to.
- An App Preview video (15 to 30 s) is optional and not made. In-App Events, custom product pages and product page tests
  are empty on purpose.

## Header and search results

Two optional images on the product page and in search, for iOS 27 and later, made by `scripts/store-creative.swift` from
`scripts/store-creative.json`:

| | Header | Search results |
|---|---|---|
| Size (px) | exactly 3840x1646 | 3:2, 1920x1280 to 3840x2560 |
| Safe area (w x h at x, y) | 1646x661 at 1097, 493 | 2168x1030 at 836, 765 |
| File | PNG, no alpha | PNG or JPEG, no alpha |

Rules: all text inside the safe area, short, no price, web address or other platform's logo, content fit for 4+. One
image serves light, dark and every device. They are reviewed with the version they are placed on; an approved one can be
swapped later without a new version.

Make them again: `scripts/store-shots.sh --only duo`, then
`swift scripts/store-creative.swift build/store-creative/creative build/store-shots/raw/duo/store-1-browse-turned.png --guides`.
With a new capture set `captureTop` in the JSON (the line under the address field), so that no toolbar shows. Read both,
then `node scripts/store-upload.mjs build/store-creative creative`, with `--dry-run` first.

## The review notes

Paste them into App Review Information, at most 4,000 bytes. These are the notes of 1.1.0. For a new version, write NEW
IN again, one line per feature with the path to it (2.3.1(a) rejects generic descriptions), and walk every path on an
iPhone and an iPad.

```
Plain is a web browser for iPhone and iPad (iOS and iPadOS 27.2 or later). Free, no purchases, no ads. Messages (end-to-end encrypted chat) and posting Site Comments need an account: please use the demo account.
On the last page of the introduction, tap Not Now.

SIGN IN (no email is sent)
1. If the search field is open, close it: swipe down (iPad: Cancel). Tap Messages (two speech bubbles) beside the address field.
2. Tap Continue with Email, type the User Name above, tap the arrow beside it.
3. Type the Password above as the 6-digit code. It is fixed and never expires. No email arrives, whatever the screen says.
4. If asked for a name, leave it blank, tap Continue. If asked about notifications, tap Not Now.
The account is @plain.review. If Messages says "Looking for your messages", tap Start Fresh, and confirm.

NEW IN 1.1
- Hide Controls (More, •••): only the page stays. Tap the bottom edge to undo. On iPad, close Messages first.
- Play Instead, on a page that can't load: a small game.
- A site's owner can manage its comments (This Is My Site, in a comment thread's menu) after adding a DNS record. They can hide or pin comments and slow or stop the thread.
- Spanish.

MESSAGES
Open Plain Team (@plain.team), Plain's help chat, in the list. On the first sign-in it says hello within about 15 seconds. Ask it something, such as "How do I hide the controls?". The first time, a card asks "Answer with Plain's AI?". Allow: Plain's AI answers. Not Now: automatic answers from our help pages. The line above an answer shows the card again. Add Friends (person+): by username or code. Nearby needs two devices on one Wi-Fi.

SITE COMMENTS
Open plainbrowser.com/support in a regular (not private) tab. Tap the comment bubble in the address field, or More (•••), then Comments.

USER CONTENT (1.2)
- Terms (plainbrowser.com/terms), agreed at sign-in: no tolerance for objectionable content or abusive users.
- Filter: public comments pass a word and link filter. Our server cannot read or filter end-to-end encrypted messages; instead a stranger's request carries one message until accepted, and sending is rate-limited.
- Report: touch and hold someone else's message (Plain Team's too) or comment, then Report. A chat: tap its name, •••, Report…. A friend request: its •••. The sheet shows what is sent.
- Block: same menus, Block @username. Their comments leave at once and they can't message you. A group has Report… and Leave Group.
- We review every report within 24 hours, remove content that breaks the rules and end abusive accounts.
- Contact: Settings > About > Support.

DELETE ACCOUNT
Messages, your picture (top right), Delete Account (last row). It may ask for the same code. If you delete the demo account, write to us: we restore it within hours.

DEFAULT BROWSER
Settings > Apps > Default Apps > Browser App > Plain. Links from other apps then open in Plain, except links an installed app claims.

BACKGROUND AUDIO
Open a Wikipedia article, tap More (•••), then Listen to Page. Lock the screen: the system voice keeps reading. A page's audio also plays on; a video pauses when you leave unless in Picture in Picture or on AirPlay.

NOTIFICATIONS
Optional. A delivered notification stays when its message is later unsent or edited.

AI
Summarize Page and Browse for Me run on the device with Apple Intelligence, only where it is on; page text stays on the device. Browse for Me sends the search to DuckDuckGo or Bing. Only messages you write to Plain Team go to Plain's AI, and only after you tap Allow. The Privacy Policy names the company.

PERMISSIONS
Asked only on use: camera, microphone or location when a website asks; the camera for a friend's code, a card or a chat photo; the microphone to dictate a search; Face ID for private tabs, hidden messages and saved cards; Local Network for Nearby.

ENCRYPTION
Only what iOS provides. ITSAppUsesNonExemptEncryption is NO.
```

| Field | Value |
|---|---|
| Sign-in required | Yes |
| User name | `scripts/review-account.sh address`. Never written in the repo |
| Password | `scripts/review-account.sh code` copies the fixed code to the clipboard. Apple asks for a code in the notes too: paste it there if they have a line for it |
| Contact | The app's TestFlight review contact |
| Attachment | A short video of what a reviewer cannot set up alone, such as a site owner's tools, which need a DNS record. Blur the address and the code, and record it on the flow that ships |

## Checks before Submit

1. **CloudKit's production schema.** An App Store build reads only Production, and a type missing there drops its records
   with no message. CloudKit Console › `iCloud.dev.abrahamgonzalez.plainbrowser` › Production › Schema must have the eight
   types of `docs/cloudkit-schema.ckdb` and their fields. If one is missing, import the schema into Development, check it,
   then Deploy Schema Changes. Or compare with
   `xcrun cktool export-schema --team-id R2PVQ496X7 --container-id iCloud.dev.abrahamgonzalez.plainbrowser --environment production`.
2. **Production answers.** `railway ssh --service plain-server -- ./plain-server status` says `readyz: ok` and every job is
   recent. `/privacy`, `/terms` and `/support` answer 200 in both languages.
3. **Reports reach a person.** Production has a moderator (`./plain-server moderators add @<handle>` adds one), and a test
   report from another account pushes to the owner's phone.
4. **The word list is on.** A listed word in a comment is refused, and nothing appears.
5. **The reviewer's path**, below.
6. **A fresh install of the build**, on an iPhone and an iPad: in Airplane Mode through the intro to an address; with no
   Apple Account; with each permission denied; a `.vcf`, an `.ics` and a `.pkpass` link; Sign in with Apple once; every
   sheet that has an anchor on the iPad.
7. **The archive.** `codesign -d --entitlements :- Plain.app` shows `aps-environment` `production` and
   `com.apple.developer.web-browser`. `plutil -p Plain.app/Info.plist` shows none of the usage strings that bar a browser.
8. **Agreements.** App Store Connect › Business shows no pending agreement and the trader status (Digital Services Act) is
   declared.

### Prove the reviewer path

Against production, in order, with the build that will be submitted, on the test iPhone. Never print the code.

1. `railway ssh --service plain-server -- ./plain-server team status`: the account is `@plain.team`, assist `on`, a device
   signed in, no watchdog problem.
2. `railway ssh --service plain-server -- ./plain-server review status`: `friends  true`, a `greeting` line, and no
   `plain team  PLAIN_TEAM_ACCOUNT ...` line. If one shows, stop: nobody greets, or the friend is not the bot.
3. Reset: `scripts/review-account.sh reset`, then `railway ssh --service plain-server -- ./plain-server review setup`.
   `review status` then says `no keys yet`, `friends  true`, `greeting none yet`.
4. On the phone: Messages, Continue with Email, the address, the code. Plain Team says hello within about 15 seconds, and
   `review status` shows `greeting done` and `keys published`.
5. Write to Plain Team. The card "Answer with Plain's AI?" shows. Not Now gives an automatic answer; Allow gives an AI answer.
6. Open plainbrowser.com/support, then its comments. There is a comment to look at and to report.
7. Report one Plain Team message and see it reach the queue. Do not block Plain Team on this account: a block ends the
   greeting for good.
8. **Last, right before Submit: step 3 again,** and nobody signs in after it.

## The review accounts

| Account | Who signs in | Credentials |
|---|---|---|
| `@plain.review` | App Review, with the fixed code | Keychain `plain-review-account`: the address and the code |
| `@plain.team` | Nobody by code. Plain's help bot signs in with its own secret | Keychain `plain-review-team`: the address and setup code that `review setup` needs |

- `plain-server review setup` makes both, with their reserved usernames, and makes them friends. Only these two addresses
  are marked `review`, the only ones a fixed code signs in to. It is safe to run again: it keeps an account it made and
  refuses one it did not make.
- The reviewer's first sign-in publishes the account's keys, and that first identity gets Plain Team's hello. Start Fresh
  and a new device never greet again.
- `review status`, the `greeting` line: `none yet` is right for a fresh account; `done` or `pending` means the hello was
  made or is queued; `none, and never will be` means that the keys are older than Plain Team: reset.
- If the reviewer deletes the account: `review setup` makes it again, with the same username and code.
- Design: `docs/decisions.md`, "App Review: the review accounts".

### The lead's order

For a server that has no review accounts yet. `railway ssh` needs `./plain-server`, not `plain-server`.

1. **Deploy the server** (`docs/messages-prod-deploy.md` §9). `/readyz` answers 200.
2. **Set the variables without a deploy**, only once that build is live everywhere: an old build must never see a fixed
   code. In a directory linked to `plainbrowser-prod`, run `scripts/review-account.sh railway`. It sets
   `PLAIN_REVIEW_EMAIL`, `PLAIN_REVIEW_CODE`, `PLAIN_REVIEW_TEAM_EMAIL` and `PLAIN_REVIEW_TEAM_CODE` from stdin with
   `--skip-deploys`. Then redeploy once. `railway ssh -- ./plain-server check-config` must pass.
3. **Create both accounts:** `railway ssh -- ./plain-server review setup`.
4. **App Review Information:** the table above.

The codes were made with `scripts/review-account.sh generate` and are in the owner's login Keychain.

### While it is in review

- Nobody signs in with the review account. The server is changed only when nothing can break for the reviewer.
- Plain Team must stay up: `team status`, as in step 1 above. A reviewer who gets no answer sees a broken feature.
- Sign-ups stay open and under `max_accounts`, and the away switch stays off.
- Every report gets a real decision within 24 hours, the reviewer's test reports included.
- The log's `kind: review_sign_in` lines show each sign-in, wrong code and lockout. A lockout means that somebody guessed:
  `scripts/review-account.sh rotate`, step 2 of "The lead's order", then
  `railway ssh -- ./plain-server review unlock`, and the new code in App Store Connect.
- After approval leave everything in place for the next version. To turn the review sign-in off, delete the four variables.

### Testing the review accounts

- `server/scripts/test.sh -run TestReview ./internal/flowtest/`, and `go test ./internal/config -run TestReviewSignIns`.
- `tools/plain-friends`, `TestReviewE2E` with `PLAIN_FRIENDS_REVIEW_E2E=<url>`, tests the old `-review` bot against a local
  dev server only. Never start that bot against production: it would sign in as `@plain.team` and fight the help bot.

## Keeping Plain Team up

In production Plain Team is the `plain-team` service on Railway: `docs/messages-prod-deploy.md` §11 sets it up, and
`docs/messages-operations.md` §9.7 has its commands and its watchdog, which mails when the bot stops. The bot retries a
full or failing disk every 30 seconds and goes on when it is fixed. On a Mac (`tools/plain-friends/launchagent.sh`, for dev
servers), "halted after a database restore" or a lost position in the stream needs `launchagent.sh new-device`, and "stop
the other one" means that two copies run on one account.

## Open with the owner

- Data processing agreements with Railway, Cloudflare and Resend, as the policy says.
- The Sign in with Apple server notification URL on the production App ID:
  `https://api.plainbrowser.com/v1/auth/apple/notifications`.
- The lawyer's read of the terms, the GPL question and the state age laws.

## Sources

App Review Guidelines (https://developer.apple.com/app-store/review/guidelines/), App Store Connect Help ("App review
information", "Screenshot specifications", "Creative assets specifications", "Age ratings values and definitions", "Manage
app privacy"), "Preparing your app to be the default browser", "Offering account deletion in your app", "Complying with
encryption export regulations", and the App Store Connect OpenAPI specification.
