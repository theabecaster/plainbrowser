# Sharing Plain with friends who don't have it

Status: research and plan, draft 1 (2026-12-04), branch `msg-phone`. Docs only: no app or
server code. The lead updates the specs after the owner sees this.

Owner, 2026-12-04: "keep the account creation simple, just add a new [way] that is elegant and
not annoying to allow users to share the app. It's not live yet: serve that URL from the server,
and for now it'll be the public beta TestFlight link." Later that day: the share link is part of
Plain's own API and the redirect happens there, so the owner can repoint it at will. The app
hardcodes Plain's link and never looks up or shows the destination. Before the tap, the link
must not reveal that it forwards to TestFlight.

Context: the same day, the owner decided against phone numbers on accounts. Account creation
stays as planned (Sign in with Apple or a passkey, then a handle). The phone research in this
lane stopped there, and `messages-phone.md` is not written. What it learned about invites
(sections 2 and 8) is used here.

## Bottom line

- **Link.** `https://plainbrowser.com/get`, fixed in the app (`FixedChoices.sharePlainURL`).
  The Go API service serves it. It answers a tiny page with Plain's own Open Graph tags (name,
  one line, icon card), so the preview in iMessage is Plain's. The page then sends the browser
  on with `<meta http-equiv="refresh" content="0; url=…">`. The target is one config value,
  today the public TestFlight link and later the App Store page. It appears only in that
  page's HTML, never in the app.
- **Where you share it.** In two places, each on the thing it acts on:
  1. **Settings → About → Share Plain**, which shares the app from the app's own page. It uses
     no account and makes no network request.
  2. **Messages → Invite a Friend**, which brings a friend into Messages: in the Add a Friend
     sheet, and under "no results" in the new-message picker. During the alpha it shares a
     single-use invite link (`/join/<code>`), because Messages needs an invite to sign up.
     After the gate lifts, the Invite a Friend row goes away and the Passport's existing Share
     My Link does the job (`/@handle`).

  Nothing else: no prompt, badge, tip, toast, "thanks for sharing", or reminder anywhere.
- **What is shared.** The link alone. The user writes their own words. iMessage draws the
  preview card from the page's tags, and Plain writes nothing in the user's voice.
- **Through an install,** nothing survives automatically, and Plain says so nowhere because
  nothing promises it. Without third-party SDKs, the honest way back is the same link: after
  installing, the friend taps the invite again (it stays in their Messages thread), and the page's
  **Open in Plain** button (`plainbrowser://join/<code>`) hands the code to Plain. Plain keeps it
  until it is used or expires. When the friend signs up with it, Messages opens on a
  conversation with whoever invited them.

## 1. Prior art and research

| Product | How it shares itself | Lesson |
|---|---|---|
| WhatsApp, Telegram, Signal | "Invite a Friend" inside the app's settings or contacts. It opens the share sheet or the system SMS composer with a link, sent from the user's own phone | User-initiated, from the user's phone: free, trusted, and the user is the sender (TCPA, below) |
| Path (FTC, 2013) | Uploaded address books without consent ([FTC](https://www.ftc.gov/news-events/news/press-releases/2013/02/path-social-networking-app-settles-ftc-charges-it-deceived-consumers-improperly-collected-personal)) | Never read contacts to grow |
| Glide vs TextMe (FCC 2015 TCPA ruling, as summarised by [Cooley](https://www.cooley.com/news/insight/2015/the-fccs-telephone-consumer-protection-act-order)) | Glide texted the whole contact list with little user control and was held to be the sender. TextMe made the user choose each invite and was not | Plain sends nothing itself. The user picks the app and the person |
| App Review 5.1.2(v) ([Apple](https://developer.apple.com/app-store/review/guidelines/)) | "Do not contact people using information collected via a user's Contacts … except at the explicit initiative of that user on an individualized basis; do not include a Select All option" | Satisfied by not touching Contacts at all: the share sheet is the user's |
| iOS, App Store apps | The home-screen icon's menu has a "Share App" item that iOS adds by itself (unverified; observed behavior, not an Apple API). TestFlight builds do not get it | After launch, the system offers its own Share App. Plain's About row stays for people already in Settings |
| Arc | Its member card was shared as a badge ([Inverse](https://www.inverse.com/input/design/the-browser-company-arc-design-interview)) | Plain's Passport already plays this part. Share Plain needs no extra flourish |

Deferred deep linking without an SDK (research for the phone lane, 2026-12-04):

- **Universal links:** Apple ignores them for apps with the default-browser entitlement
  ([Apple](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser)).
  Plain's links route through `plainbrowser://` and through Plain recognising its own domain
  when it loads one (auth §3).
- **App Store and custom product page tokens** feed analytics only and never reach the app
  ([Apple forum, App Store Connect engineer](https://developer.apple.com/forums/thread/757367);
  [campaign links](https://developer.apple.com/help/app-store-connect-analytics/acquisition/campaign-links/)).
  TestFlight passes nothing either (unverified, and no Apple doc claims it does).
- **Pasteboard:** a programmatic read prompts the user (iOS 16+). `UIPasteControl` pastes
  without a prompt, and only on the user's tap
  ([Apple](https://developer.apple.com/documentation/uikit/uipastecontrol)). Fingerprinting
  (matching address and device model across the install) is what SDKs sell. It is guesswork,
  and it would mean tracking. Plain does neither.
- **Smart App Banner** `app-argument` reaches an installed app from Safari only, and needs an
  App Store id ([Apple](https://developer.apple.com/documentation/webkit/promoting-apps-with-smart-app-banners)).
  It is useful after launch and not before.
- **App Clip:** it can hand data to the full app through an App Group
  ([Apple](https://developer.apple.com/documentation/appclip/sharing-data-between-your-app-clip-and-your-full-app)).
  But it is a second product to build, review and keep alive for one code. Rejected.

So the honest design is the one in the bottom line: the link is the carrier, and the friend
taps it again after installing. The page says nothing about the mechanics. Its Open in Plain
button is simply there.

## 2. Where the share affordance lives

Rules applied: options live on the object (`ui-reference.md`, "Options live on the object");
every control earns its place in the current state (`state-rules.md`); nothing outside Messages
mentions an account (owner, placement §6); no nags, tips or badges (placement §10).

| Place | Control | Shows when | Why it earns the place |
|---|---|---|---|
| Settings → About | Row **Share Plain**, `square.and.arrow.up`, first in the section above Source Code | Always | About is the app's own page. Sharing acts on the app. Nobody meets it unless they went there |
| Messages → Add a Friend sheet (from the list's empty state and the Passport) | Row **Invite a Friend**, `person.badge.plus`, after Share My Link | While the invite gate is on (`invite_gate`, moderation §8) | In the alpha, a friend without Plain can't sign up without a code, and a handle link can't bring them in. This row is the only way |
| Messages → new-message picker, after an exact handle search finds nothing | Under the system no-results view, one quiet button, **Invite a Friend**, the same action | While the gate is on. After it, **Share My Link** in the same slot | The user just looked for someone who is not here. This is the moment the action is needed, on the thing they were doing |
| Page sheet, start screen, tab switcher, intro, update intro, notifications | — | Never | The browser surfaces are for pages. Placement §10's intrusion check |
| Plain's in-app share sheet (Share on a page) | — | Never | That sheet shares the page, not the app |

**After the gate lifts** (moderation §8, `plain-server gate off`): Invite a Friend leaves both
places. The Passport's Share My Link (`https://plainbrowser.com/@handle#k=…`, plan §7) becomes
the Messages way. Its web page gains the same Get Plain button for people without Plain
(section 4). One concept per state, never two rows that do almost the same thing.

### Invite a Friend, row states (alpha)

`GET /v1/invites` gains a `mint` object (section 6). The row reflects it:

| State | Row | Footer (one sentence, as `ui-reference.md` asks of a disabled row) |
|---|---|---|
| Can mint, `left` = 1 to 3 | Enabled, value "2 left" | none |
| `left` = 0 | Disabled, value "None left" | "You can invite again on December 9." (`next_at`) |
| Account under 7 days old | Disabled, no value | "You can invite friends from December 11." (`next_at`) |
| Inviter on hold or banned (moderation) | Disabled, no value | none. The ban notice already explains |
| Offline, or the read failed | Enabled, no value | none. A tap tries and says why it failed (below) |

The value and footer come from the last `GET /v1/invites`, read when the sheet opens. Nothing
loads at launch.

## 3. What is shared

| Action | Activity item | Text | Network |
|---|---|---|---|
| Share Plain | One `URL`, `https://plainbrowser.com/get`, through a `UIActivityItemSource` that returns `LPLinkMetadata` (title "Plain", the app icon from the bundle). The sheet's header then shows Plain's icon and name without a fetch | None | None from the app. The recipient's preview is fetched by the sender's Messages, from Plain's page |
| Invite a Friend (alpha) | One `URL`, the `url` returned by `POST /v1/invites` (`https://plainbrowser.com/join/<code>`), with the same metadata source (title "Plain") | None | One `POST /v1/invites`, on the tap |

- **Why the link alone** (the lead asked for "a short message plus" the link; this decides
  against it). Any prefilled sentence is Plain speaking in the user's voice, which is the "cheap
  feel" the owner rules out. It would also have to be translated and would go stale. iMessage,
  WhatsApp and Telegram all draw a card from the page's tags, so the link already carries
  Plain's name and icon. The user adds their own words in the target app. If the owner wants
  a line, the only acceptable one is factual ("Plain, a web browser for iPhone.") and goes in
  the OG description, not the message.
- **The share sheet, not `MFMessageComposeViewController`.** The share sheet lists every
  messenger and the system's people row. It already handles iPads without SMS. It makes the
  user pick the app and the person, which is the TCPA and 5.1.2(v) posture above. No
  `canSendText()` branch is needed.
- **Anchoring:** a popover from the row on iPad and the Duo's inner screen. A sheet on phones.
- **One mint per tap.** The code is minted on the tap and only then shared. If the user cancels
  the sheet (`completed == false`), the app deletes the code at once (`DELETE /v1/invites/{id}`)
  so it does not use up one of the 3. If that delete fails, the code expires in 7 days as any
  code does. If the sheet completes, the code stays. The app cannot know who got it, and does
  not ask.

## 4. Server: the `/get` page and the invite pages

### 4.1 Host and routing

- `plainbrowser.com` (the apex) points at the same Railway Go service as `api.plainbrowser.com`,
  DNS-only at Cloudflare like `api.` (memory note: Cloudflare's proxy has a 100 s idle limit
  and buffering). The service routes by `Host`: `api.` gets `/v1/…`. The apex gets the web
  routes: `/get`, `/get.png`, `/join/<code>`, `/@<handle>`, `/.well-known/apple-app-site-association`
  (auth §3), and `/support` (moderation §11). No `/v1` on the apex, and no web route on `api.`.
- In `dev`: `dev.plainbrowser.com` serves the same routes with its own config (auth §3 already
  gives it the RP id). Plain Dev's `FixedChoices.sharePlainURL` reads the host from the
  `Info.plist` value auth §3 sets per build, so Plain Dev shares the dev link.

### 4.2 `GET /get` and `HEAD /get`

**Choice: a 200 page with Open Graph tags and a meta refresh, not a bare 302.**

| | Bare `302 Location: <target>` | 200 page, OG tags, `meta refresh 0` (chosen) |
|---|---|---|
| iMessage preview | Messages' link-preview loader follows HTTP redirects, so the card would be TestFlight's ("Join the … beta – TestFlight – Apple"). That reveals the destination and isn't Plain's look (redirect-following: unverified for LinkPresentation, but standard for HTTP clients) | Plain's title, line and image, if the loader reads the page and does not follow the meta refresh. **Proof P1** below |
| A browser tap | Instant | Instant: the refresh fires at 0 s. A visible "Get Plain" link is the fallback for a browser with refresh off |
| Repoint | Same | Same |
| Cost | Nothing | About 1.5 KB of HTML plus one image, cached |

If P1 shows that Apple's loader follows a meta refresh, the page drops the refresh and keeps the
visible **Get Plain** button: one more tap, still Plain's card. That fallback is written into the
handler as a config switch (`GET_PLAIN_AUTO=0`), not a code change.

**Response.** `200`, `Content-Type: text/html; charset=utf-8`, rendered once at start with
`html/template` (the target is attribute-escaped) and served from memory:

```html
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Plain</title>
<meta name="description" content="A web browser for iPhone.">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Plain">
<meta property="og:title" content="Plain">
<meta property="og:description" content="A web browser for iPhone.">
<meta property="og:url" content="https://plainbrowser.com/get">
<meta property="og:image" content="https://plainbrowser.com/get.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<link rel="apple-touch-icon" href="/get.png">
<meta http-equiv="refresh" content="0; url={{.Target}}">
<style>{{.CSS}}</style>
</head>
<body><main><h1>Plain</h1><a href="{{.Target}}">Get Plain</a></main></body>
</html>
```

| Header | Value | Why |
|---|---|---|
| `Cache-Control` | `public, max-age=300` | Previews stay quick, and a repoint is live within 5 minutes |
| `Content-Security-Policy` | `default-src 'none'; img-src 'self'; style-src 'sha256-<hash of CSS>'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'` | No script at all. Nothing else loads |
| `Referrer-Policy` | `no-referrer` | The destination does not learn the user came from this page (and so whom it was shared by) |
| `X-Content-Type-Options` | `nosniff` | |
| `Set-Cookie` | never | No state, no tracking |

- **The target** is the environment variable `GET_PLAIN_URL`, read at start. It is valid only
  as an absolute `https` URL whose host is `testflight.apple.com` or `apps.apple.com`, with no
  userinfo, under 512 bytes. To repoint: change the Railway variable, which redeploys the
  service (about a minute). No database, command or app release is involved. An in-memory
  cache with a database row was considered and rejected: a redeploy is already "at will", and a
  row would add a write path for a value that changes about twice in the product's life.
- **Unset or invalid target:** the service still starts (a bad link value must never take
  Messages down). It logs `get_url_invalid` once, and `/get` serves the same page without the
  refresh, with the line "Plain isn't available yet." and no link. `/readyz` stays green, and
  `plain-server status` shows `get_url: unset`.
- **Query strings and fragments are ignored.** `/get?anything` serves the same bytes and is not
  logged beyond the route template (operations 9.4). There are no referral codes on `/get`: it
  counts nothing about anyone.
- `HEAD /get` gives the same headers and no body. Any other method gives `405`. `/get/` gives
  `308` to `/get`. Any other path under `/get` gives `404`.
- **`GET /get.png`:** a 1200×630 PNG, the paper ground with the app icon and "Plain" in the
  intro's New York face, embedded with `//go:embed`. `Cache-Control: public, max-age=86400`. The
  `Brand/` icon is its source, and the image is built once by hand, not at runtime.
- No rate limit of its own: the page is a constant from memory. Railway's edge and the
  general per-address limit (wire §15) cover floods.

### 4.3 `GET /join/<code>` (alpha) and `GET /@<handle>`

These pages exist in the specs already (auth §6.3, plan §7). This doc fixes what they show and
ties them to `/get`:

- **Same tags as `/get`** (title "Plain", same line and image), so every Plain link previews
  the same. No handle or code appears in any tag, and the page never looks up the code. A
  preview fetch therefore costs nothing against the invite attempt limits (moderation §8) and
  reveals nothing about the code. That is why `/join` does not call the wire's
  `GET /v1/invites/{code}/preview`.
- **No meta refresh.** Two buttons, full width, equal height: **Get Plain** (`href="/get"`,
  which redirects as above, so `/get` stays the one place to repoint) and **Open in Plain**
  (`plainbrowser://join/<code>`). The code in the button is the path segment normalised by auth
  §6.3's rules and inserted only if it passes them. Otherwise the button is left out.
  `/@<handle>` is the same with `plainbrowser://add/<handle>` and the handle shown as text
  (plan §7).
- **One line of body text:** "You're invited to Plain." on `/join`, and "@ana" on `/@ana`. Never
  the inviter's name on `/join`: the sender's own message already says who it is from.
- When Plain loads its own `/join/` or `/@` address (as default browser, or a link opened in
  Plain), it never shows the page. It handles the link natively, as auth §3 and plan §7 say.
  `/get` loaded in Plain is shown as a page, like any other.

## 5. The invited friend: install, first run, the waiting conversation (alpha)

| Step | What happens | What survives |
|---|---|---|
| 1. Ana taps Invite a Friend and sends the link to Ben in iMessage | Ben sees Plain's card | — |
| 2. Ben taps it, without Plain | Safari shows `/join/<code>`: "You're invited to Plain.", Get Plain, Open in Plain | The link in Ben's thread; the Safari tab |
| 3. Get Plain | `/get` sends him to TestFlight: install TestFlight, then Plain (Apple's own two steps) | Nothing passes through the install |
| 4. Ben opens Plain from the home screen | The normal intro, unchanged, including its optional Messages step | No code yet |
| 5a. Ben goes back to the invite (thread or Safari tab) and taps it, or Open in Plain | `plainbrowser://join/<code>` opens Plain. Plain stores the code as the **pending invite** (below). If the intro is up, its Messages step shows "@ana invited you." in place of "For friends who use Plain." (the handle from `GET /v1/invites/{code}/preview`, which the app calls once). If the intro is done, the Messages chip's Passport screen opens with the same line | The code, on the device, until used or expired |
| 5b. Ben skips that and taps the Messages chip later | Sign-up asks for the invite (auth §6.3, `invite_required`). The field has the system **Paste** control (`UIPasteControl`, no prompt), and the code can be typed | — |
| 6. Continue with Apple or Use a Passkey | The pending code is sent with the sign-up (Apple: `POST /auth/signup` with the ticket; passkey: `register/begin`'s `invite_code`). The user's tap on Continue is the consent auth §6.3 asks for ("never redeemed without the user's tap") | — |
| 7. Handle, print, enrollment | As planned. Then, instead of the search field, Messages opens on a conversation with Ana (empty, the composer ready, keyboard down) | `account.inviter` (section 6) |

**Pending invite** (changes placement §5 "Pending intent", which keeps intents in memory only):
an invite code that arrives by link is written to the app's own `UserDefaults` with the time it
arrived. It is deleted when sign-up uses it, when the server refuses it (`invite_invalid`), on
sign-in to an existing account, or 7 days after it arrived (a code's whole life, moderation §8).
It is not secret beyond the code itself (single use, auth §3), it never leaves the device except
in the sign-up call, and Clear History and Data deletes it. Only the latest one is kept: a second
link replaces the first.

**The waiting conversation.** At redemption the server sets `accepted(inviter, invitee)` (wire §8),
so Ben's first message is never a request for Ana. Ben's app creates the DM with Ana, which sets
`accepted(Ben, Ana)` as any DM creation does, and pins Ana's key on first use like any handle
search (protocol §5). On Ana's phones the conversation appears when Ben's app creates it, with
one structural line at its top: "Joined with your invite." Ana gets no push. She invited him, the
conversation shows up in her list, and Plain does not announce arrivals.

**What does not survive, honestly:** if Ben never taps the link again and never pastes the code,
he signs up like anyone with a code from elsewhere, or not at all during the alpha. Nothing
guesses. Plain shows no copy about this, because no screen promises otherwise.

## 6. Spec changes this needs (for the lead, after the owner sees this)

| Spec | Change |
|---|---|
| Plan `messages.md` | §4 Discovery: add Settings → About → Share Plain (`/get`) and Messages' Invite a Friend (alpha). §7 Finding friends: Invite a Friend in the alpha, Share My Link after. §9: `/get` serves a page with no cookies and no logging beyond the route |
| Placement `messages-placement.md` | §5 flows: Invite a Friend (sheet and picker), the persistent pending invite (replaces "kept in memory" for invites only), landing in the inviter's conversation. §9 string and motion rows from section 7 here. §10: "no share prompts" |
| Auth `messages-auth.md` | §3: the apex serves web routes, `api.` serves `/v1` only. §6.3: the pending invite is sent with sign-up. §9.1: `account.inviter` = `{"account_id","handle"}` while the account is under 7 days old and the inviter exists, else null (so a lost `SignedIn` still lands Ben in Ana's conversation on his next sign-in) |
| Wire `messages-api.md` | §8: redemption sets `accepted(inviter, invitee)` in the account transaction. §11: `GET /v1/invites` adds `"mint": {"left": n, "next_at": ms \| null, "allowed": bool}`. §11: an `invite_used` structural queue row (`invite_id`, `account_id`) to the inviter's devices, for "Joined with your invite." and the Invites list. §15: the general per-address limit covers the web routes |
| Protocol | None. The DM and pinning are unchanged |
| Storage `messages-storage.md` | One nullable column on the conversation, `joined_via_invite` (bool), set from `invite_used`, which drives the structural line. The pending invite lives in `UserDefaults`, outside `messages.sqlite` |
| Moderation | §8: the 3 codes also count cancelled shares until the app's delete lands. No other change. §11: `/support` is on the apex |
| Operations | §9.2: `plain-server status` shows `get_url` (set or unset, and the host only). The env var is listed with the service's config. §11: `GET_PLAIN_URL`, `GET_PLAIN_AUTO` |
| `docs/ui-reference.md` | Settings → About gains "Share Plain" (the row list in "Settings" names About's contents) |
| `docs/state-rules.md` | Rows for Share Plain and Invite a Friend (section 2 here) |
| Update intro `messages-update-intro.md` | None. It is off while the gate is on, and the pending-invite line applies to its step as to the intro's |
| `FixedChoices.swift` | `sharePlainURL` (from the build's host), `pendingInviteLifetime = 7 days`. Reasons as comments |

## 7. Strings and motion

### String inventory

| Text | Where | Need it answers | Symbol or motion instead? | Final |
|---|---|---|---|---|
| Share Plain | About row | Send the app to someone | `square.and.arrow.up` with the words. The glyph alone reads as "share this page" | **Share Plain** |
| Invite a Friend | Add a Friend sheet row, picker no-results | Bring someone into Messages | `person.badge.plus` with the words | **Invite a Friend** |
| 2 left / None left | Row value | Codes are limited | numericText when it changes | as written |
| You can invite again on December 9. | Footer, at 0 | Why it's off, and when | No | as written |
| You can invite friends from December 11. | Footer, new account | Why it's off, and when | No | as written |
| You're offline. · Messages can't be reached right now. | Under the row after a failed mint | Why nothing opened | — | Placement §5 |
| @ana invited you. | Intro step and Passport screen, in place of the first line | Why this screen matters now, and who | The handle | as written |
| Joined with your invite. | Top of the inviter's conversation, structural | Who this new person is | No | as written |
| Plain · A web browser for iPhone. | OG title and description | What the card is | The icon card | as written |
| You're invited to Plain. · Get Plain · Open in Plain | `/join` page | What this is; the two ways forward | — | as written |
| Plain isn't available yet. | `/get` with no target | Honest dead end | — | as written |
| **Cut** | — | No need | — | "Tell a Friend", "Spread the word", "Love Plain?", any thanks after sharing, any prefilled message, "Your friend's chat is waiting", "Download the app", "Install TestFlight first" (Apple's page says that itself) |

### Motion inventory

| State | Shown by | Spring | Haptic | Reduce Motion |
|---|---|---|---|---|
| Share Plain tap | The system share sheet rises (popover on wide screens) | system | none | system |
| Invite a Friend tap, minting | The row's glyph pulses (`symbolEffect(.pulse)`) until the sheet rises. A mint over 1 s keeps pulsing. No spinner | — | none | static glyph |
| Mint failed | The footer line fades in under the row | `snappy(0.15)` | `failed` | no motion |
| Share completed (invite) | "2 left" ticks to "1 left" | numericText | none | no motion |
| Share cancelled (invite) | Nothing (the code is deleted quietly) | — | none | — |
| Invited friend lands | After the print's Done, the Messages surface rises and the conversation with Ana is already pushed: one motion, not two | intro springs | none | crossfade |
| "@ana invited you." | Replaces the first line with no animation (it is there when the step appears) | — | none | — |

## 8. Signposts, tests and proofs

**Signposts** (`PerfSignposts`, plan §8's inventory gains them):
`sharePlain` (row tap to sheet presented), `inviteMint` (tap to sheet presented, including the
request), `inviteLinkOpened` (scheme received to pending invite stored and the screen shown),
`inviteLanding` (Done to the inviter's conversation drawn).

**Server tests (Go, `-race`):**
- G1 `/get` with a valid target: 200, the exact OG tags, the refresh and the link carrying the
  target attribute-escaped, the headers of 4.2, no `Set-Cookie`. `HEAD` the same, with no body.
- G2 With the target unset, and with each invalid form (http, another host, userinfo, 513
  bytes, a `javascript:` URL, a target containing `"` or `>`): the service starts, `/get` serves
  "Plain isn't available yet." with no refresh and no link, and one `get_url_invalid` log line.
- G3 `GET_PLAIN_AUTO=0`: no refresh, the link stays.
- G4 `/get?x=<sentinel>`: the same bytes, and the sentinel appears in no log line (operations
  9.4's sentinel test).
- G5 Host routing: `/get` on `api.` gives 404, and `/v1/…` on the apex gives 404.
- G6 `/join/<code>`: the tags carry no code, and the Open in Plain href holds the normalised code
  only when it passes auth §6.3. A bad code renders without the button. The handler makes no
  database query (a test database that fails every query still gets 200).
- G7 `POST /v1/invites` then `GET /v1/invites`: `mint.left` falls. `DELETE` restores it. At 0,
  `next_at` is the earliest of the next expiry and the end of the 7-day window. A new account
  has `allowed: false` with `next_at` = creation + 7 days.
- G8 Redemption sets `accepted(inviter, invitee)` and queues one `invite_used` row to each of
  the inviter's devices in the account transaction. A rollback leaves neither.

**App tests:**
- A1 (`swift test`) `sharePlainURL` per build host. The activity item source returns the URL and
  metadata without a network call (the HTTP seam records none).
- A2 Pending invite: stored on `plainbrowser://join/<valid>`, refused for an invalid code,
  replaced by a newer link, deleted on use, on `invite_invalid`, on sign-in to an existing
  account, at 7 days (injected clock) and by Clear History and Data. It survives a relaunch.
- A3 (UI, `-PlainTestMessages`) About → Share Plain presents the share sheet with one URL item.
  Invite a Friend with the scripted server: the four row states of section 2, mint then cancel
  sends the `DELETE`, mint then complete ticks the value.
- A4 (UI) Scheme with the intro up: the Messages step shows "@ana invited you." Sign-up sends
  the code, and Done lands in the conversation with Ana. With `SignedIn` lost (scripted), the
  next sign-in's `account.inviter` lands there too, once.
- A5 Picker: an exact handle search with no result shows Invite a Friend while the gate is on,
  and Share My Link after.
- Matrix: `matrix.sh --quick` on About (`se`, `17`, `duo-inner`, `ipad-mini`) and on the Add a
  Friend sheet in each row state.

**Proofs** (added to plan §14):
- P1 **Preview.** A message containing `https://dev.plainbrowser.com/get`, sent from an iPhone
  in iMessage, shows Plain's title and image and not TestFlight's. Also checked in WhatsApp and
  Telegram on the same phone. If the card is TestFlight's, set `GET_PLAIN_AUTO=0` and recheck.
- P2 **Tap.** Tapping that card on an iPhone without Plain reaches the TestFlight page in one tap.
  On a Mac and on Android it reaches TestFlight's web page.
- P3 **Back from install.** On a clean iPhone: an invite link, then Get Plain, install, back to
  the thread, tap, Open in Plain. Plain opens with the pending invite, and sign-up lands in
  the inviter's conversation.

## 9. Failure handling

| Case | Behavior |
|---|---|
| Mint offline or 5xx | No sheet. The footer says "You're offline." or "Messages can't be reached right now." The next tap tries again |
| Mint `invite_limit` (raced past the cached value) | The row refreshes from `GET /v1/invites` and shows its state |
| Delete after a cancelled share fails | Ignored. The code expires in 7 days |
| `plainbrowser://join/` with a malformed code | Ignored. Nothing is stored, and Plain opens normally |
| Preview call for "@ana invited you." fails or says `used`/`expired` | The step shows its normal line. The code is still tried at sign-up, and `invite_invalid` there clears it ("That invite code doesn't work.", auth §10) |
| The inviter deleted their account before Ben signs up | Redemption checks the inviter (auth §6.3). If it fails, `invite_invalid` |
| The inviter deleted after redemption | `account.inviter` is null, and Done ends in the search field as usual |
| `/get` target unset | Section 4.2 |

## 10. Privacy and policy

- Share Plain makes no request and reads nothing: no contacts, no pasteboard, no tracking. The
  shared link has no referral code, so the server cannot tell who shared it.
- An invite link is per sender by necessity (the gate). It already exists in the specs and
  stores only the code's hash (moderation §8).
- The `/get` and `/join` pages set no cookies, load nothing from other hosts and log only the
  route template (operations 9.4). The privacy promise (plan §3.1) is unchanged: "Plain never
  tells its server which pages you visit" holds, because these requests are made only by people
  who open Plain's own links.
- App Review: user-initiated, per person, through the system share sheet, with no Contacts
  access (5.1.1(iii), 5.1.2(v)). TCPA: Plain sends no message itself.

## Open questions for the owner

None. Two choices are made here that the owner may revisit cheaply:

1. **The link alone, no prefilled message** (section 3). The alternative is the line "Plain, a
   web browser for iPhone." before the link.
2. **Share Plain only in About** (plus Messages' invite in the alpha). The alternative is adding
   it to Settings' top level, which costs another top-level row.

## Review history

- Draft 1, 2026-12-04. Scope changed twice by the owner the same day: phone-number accounts
  were researched (providers, SMS pumping, reverse SMS, contact discovery), then dropped. This
  doc replaces `messages-phone.md`.
