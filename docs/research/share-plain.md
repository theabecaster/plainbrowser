# Sharing Plain with friends who don't have it

**Built:** Share Plain and Invite a Friend share `FixedChoices.sharePlainURL`
(`FeatureUI/Passport/PassportCoordinator.swift`), and the server serves `/get`, `/get/go` and
`/join` (`server/internal/web/web.go`). Where this draft and the code differ, the code and
`docs/decisions.md` win.

Original status: research and plan, draft 4 (2026-12-04), branch `msg-phone`. Docs only: no app or
server code. The lead updates the specs after the owner sees this.

Owner, 2026-12-04: "keep the account creation simple, just add a new [way] that is elegant and
not annoying to allow users to share the app. It's not live yet: serve that URL from the server,
and for now it'll be the public beta TestFlight link." Later that day: the share link is part of
Plain's own API and the redirect happens there, so the owner can repoint it at will. The app
hardcodes Plain's link and never looks up or shows the destination. Before the tap, the link
must not reveal that it forwards to TestFlight.

Context: the same day, the owner decided against phone numbers on accounts. Account creation
stays as planned (Sign in with Apple or a passkey, then a handle). The phone research in this
lane stopped there, and `messages-phone.md` is not written. What it learned about invites is
used in section 1.

## Bottom line

- **Link.** `https://plainbrowser.com/get`, fixed in the app (`FixedChoices.sharePlainURL`).
  The Go API service serves it as a tiny page with Plain's own Open Graph tags, so the preview
  in iMessage is Plain's. The page sends the browser on at once to `/get/go`. That route is
  Plain's server redirect (`302`) to one config value: today the public TestFlight link, later
  the App Store page. The destination appears in no HTML and nowhere in the app, and a repoint
  takes effect on the next tap.
- **Where you share it.** In two places, each on the thing it acts on:
  1. **Settings → About → Share Plain**, which shares the app from the app's own page. It uses
     no account and makes no network request.
  2. **Messages → Invite a Friend**, always (alpha and after), which brings a friend into
     Messages: in the Add a Friend sheet, and in the new-message picker after an exact handle
     search finds no one. During the alpha it shares a single-use invite link,
     `https://plainbrowser.com/join#<code>`; the code is in the fragment, which never reaches any
     server or log. After the invite gate lifts, the same row shares the person's own link
     (`/@handle`), so it stays one row with one meaning (owner, 2026-12-04: keep the invite in the
     public app too).

  Nothing else: no prompt, badge, tip, toast, "thanks for sharing", or reminder anywhere.
- **What is shared.** The link alone. The user writes their own words, and the card comes from
  the page's tags.
- **Through an install,** nothing survives automatically. Without SDKs, the honest way back is
  the link itself. The invite page says, in one line, to come back after installing and tap
  **Open in Plain** (`plainbrowser://join#<code>`). Plain keeps that code until it is used or
  dead. After sign-up, Messages opens a message to whoever invited them, ready to type.

## 1. Prior art and research

| Product | How it shares itself | Lesson |
|---|---|---|
| WhatsApp, Telegram, Signal | "Invite a Friend" inside the app's settings or contacts. It opens the share sheet or the system SMS composer with a link, sent from the user's own phone | User-initiated, from the user's phone: free, trusted, and the user is the sender (TCPA, below) |
| Path (FTC, 2013) | Uploaded address books without consent ([FTC](https://www.ftc.gov/news-events/news/press-releases/2013/02/path-social-networking-app-settles-ftc-charges-it-deceived-consumers-improperly-collected-personal)) | Never read contacts to grow |
| Glide vs TextMe (FCC 2015 TCPA ruling, as summarised by [Cooley](https://www.cooley.com/news/insight/2015/the-fccs-telephone-consumer-protection-act-order)) | Glide texted the whole contact list with little user control and was held to be the sender. TextMe made the user choose each invite and was not | Plain sends nothing itself. The user picks the app and the person |
| App Review 5.1.2(v) ([Apple](https://developer.apple.com/app-store/review/guidelines/)) | "Do not contact people using information collected via a user's Contacts … except at the explicit initiative of that user on an individualized basis; do not include a Select All option" | Satisfied by not touching Contacts at all: the share sheet is the user's |
| iOS, App Store apps | The home-screen icon's menu has a "Share App" item that iOS adds by itself (unverified; observed behavior, not an Apple API). TestFlight builds do not get it | After launch, the system offers its own Share App. Plain's About row stays for people already in Settings |
| Arc | Its member card was shared as a badge ([Inverse](https://www.inverse.com/input/design/the-browser-company-arc-design-interview)) | Plain's Passport already plays this part. Share Plain needs no extra flourish |

Deferred deep linking without an SDK:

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

## 2. Where the share affordance lives

Rules applied: options live on the object (`ui-reference.md`); every control earns its place in
the current state (`state-rules.md`); nothing outside Messages mentions an account (placement
§6); no nags, tips or badges (placement §10).

| Place | Control | Shows when | Why it earns the place |
|---|---|---|---|
| Settings → About | Row **Share Plain**, `square.and.arrow.up`, first in the section above Source Code | Always | About is the app's own page, and sharing acts on the app. Nobody meets it unless they went there |
| Messages → Add a Friend sheet (from the list's empty state and the Passport) | Row **Invite a Friend**, `person.badge.plus`, after Share My Link | Always: a single-use code while the invite gate is on (moderation §8), the person's own link after | In the alpha, a friend without Plain can't sign up without a code. This row is the only way in |
| Messages → new-message picker | One quiet button, **Invite a Friend**, under the system no-results view, with the same states as the row | Only after an exact handle search **succeeded** with no match, always; after the gate lifts it shares the person's own link instead of a code. Not after a failed search (that shows its failure line) | The user just looked for someone who is not here, so the action is needed now, on the thing they were doing. The search field stays editable |
| Page sheet, start screen, tab switcher, intro, update intro, notifications, Plain's page share sheet | — | Never | Browser surfaces are for pages (placement §10's intrusion check). The page share sheet shares the page, not the app |

**After the gate lifts** (`plain-server gate off`), Invite a Friend stays in both places (owner,
2026-12-04). Its action changes, not its name: it shares the person's own link
(`https://plainbrowser.com/@handle#k=…`, plan §7), whose page gains the same Get Plain button
(section 4.4). In the Add a Friend sheet, Invite a Friend then replaces Share My Link, so the sheet
never shows two rows that do the same thing; the Passport keeps Share My Link for the person's
own card.

### Invite a Friend, states (alpha)

`GET /v1/invites` gains a `mint` object: `{"allowed": bool, "left": n, "next_at": ms | null,
"reason": "new" | "limit" | "hold" | null}`. `left` is the minimum of the two moderation limits
(3 unused and unexpired; 3 minted in any 7 days, counting revoked codes too). `next_at` is the
first time **both** limits allow another mint. It is null when `allowed` is true or when no time
applies (`hold`). The read happens when the sheet or picker opens, never at launch. While the
sheet is open, the app reads again at `next_at`.

| State | Control | Footer (one sentence; dates in the user's locale, with the time when it is today) |
|---|---|---|
| Allowed | Enabled, value "2 left" | none |
| `limit` | Disabled, value "None left" | "You can invite again on December 9." |
| `new` (account under 7 days) | Disabled | "You can invite friends from December 11." |
| `hold` (moderation's hold, or banned) | Disabled | "You can't invite friends right now." |
| Unread (offline, or the read failed) | Enabled, no value | none. A tap tries and says why it failed |
| Minting | Disabled, VoiceOver "Creating invite" | after 1 s, "Creating invite…" in the footer |

An unshared code (section 3) counts toward `left` on the server. Locally it means the next tap
shares it again instead of minting. So while one exists and is `valid`, the control is enabled in
every state except `hold`, whatever `allowed` says, and its value reads "1 ready".

## 3. What is shared, and the mint

| Action | Activity item | Text | Network |
|---|---|---|---|
| Share Plain | One `URL`, `https://plainbrowser.com/get`, through a `UIActivityItemSource` that returns `LPLinkMetadata` (title "Plain", the app icon from the bundle), so the sheet's header needs no fetch | None | None from the app. The preview is fetched by the sender's messenger from Plain's page |
| Invite a Friend | One `URL`, `https://plainbrowser.com/join#<code>`, same metadata source | None | `POST /v1/invites` when no unshared code exists |

- **The link alone.** Any prefilled sentence would be Plain speaking in the user's voice, the
  feel the owner rules out. It would also need translating and would go stale. The card already
  carries Plain's name and icon, and the user adds their own words in the target app. (The lead
  asked for "a short message plus" the link. This decides against it, as an owner-reversible
  choice below.)
- **The share sheet, not `MFMessageComposeViewController`.** It lists every messenger and the
  system's people row, and it works on iPads without SMS. The user picks the app and the
  person, which is the TCPA and 5.1.2(v) posture above.
- **Anchoring:** a popover from the control on iPad and the Duo's inner screen, a sheet on phones.

**The mint, exactly:**

1. **One at a time, bound to its owner.** The control is disabled from the tap until the share
   sheet closes or the mint fails. Every attempt carries the signed-in account id and a random
   attempt id. A result whose account is no longer the signed-in one, or whose attempt is not
   the current one, is dropped without touching storage.
2. **Reuse first.** The app keeps at most one **unshared code** (id, code, expiry) in the
   Keychain, this device only (the allowlisted Keychain file, plan §8). If one exists, still
   unexpired, and `GET /v1/invites` lists its id as `valid`, the tap shares it without a mint.
3. **Otherwise mint** with `POST /v1/invites` and an idempotency key (wire §3, `idem`), kept in
   memory for this attempt only. A network failure retries once at once with the same key, which
   returns the same code if the first request committed. The answer is stored as the unshared
   code before the sheet opens. The replay record on the server holds the code's response for
   wire §3's 24 hours, the same as any idempotent answer.
4. **Bounded.** No answer within 10 s, retry included: the attempt ends with "Messages can't be
   reached right now." and the key is dropped. Accepted limit: if that attempt had committed, one
   code nobody received holds a slot until it expires (7 days at most). No longer-lived key is
   kept to avoid it, since it would outlive the server's 24-hour replay window anyway.
5. **Context.** If the sheet or picker that started it has closed, or the app left the
   foreground, the answer is stored and no share sheet appears. The next tap shares it (step 2).
6. **After the sheet.** `completed == true`: the unshared code is cleared, but only if it is still
   the code (by id) that this sheet shared. The app cannot know
   who got it and does not ask. `completed == false`: the code stays unshared, so cancelling
   costs nothing. No delete is sent, so the weekly limit stays exactly moderation's.
7. **Sign-out and Delete Account** clear the unshared code and the key with the other Messages
   Keychain items.

## 4. Server: `/get`, `/get/go`, `/join`, `/@handle`

### 4.1 Host and routing

- `plainbrowser.com` (the apex) points at the same Railway Go service as `api.plainbrowser.com`.
  `api.` is DNS-only at Cloudflare, because Cloudflare's proxy has a 100 s idle limit and
  buffering. The apex instead sits behind the site's Cloudflare Worker (2026-12-05,
  `docs/messages-prod-deploy.md`): the Worker serves `/` and `/a/*` and passes every other path
  to the service with the Host kept; the web routes are short requests, so the proxy's limits do
  not matter there. The service routes by exact `Host`. `api.plainbrowser.com` serves `/v1/…` and the
  moderation review routes `/ops/…` (auth §5.6, moderation §6, unchanged), and no web route. The
  apex serves only the web routes: `/get`, `/get/go`, `/get.png`, `/join`, `/@<handle>`,
  `/.well-known/apple-app-site-association` (auth §3), `/support` (moderation §11), `/c` (a shared
  comment, site-comments §9) and `/brand/mark@2x.png` (the sign-in email's mark). Any other
  `Host` gets `421` with an empty body.
- In `dev`, `dev.plainbrowser.com` serves the same web routes with its own config. Plain Dev's
  `sharePlainURL` takes its host from the `Info.plist` value auth §3 sets per build, so Plain Dev
  shares the dev link.

### 4.2 Choice: a page that hands off to a server redirect

| | Bare `302` at `/get` | Page with OG tags; `meta refresh 0` to `/get/go`, which `302`s (chosen) |
|---|---|---|
| Preview in iMessage | The preview loader follows HTTP redirects, so the card would be TestFlight's. That reveals the destination and is not Plain's look (redirect-following is unverified for LinkPresentation, but standard for HTTP clients) | Plain's title, line and image, provided the loader reads the page and does not follow the meta refresh. **Proof P1** |
| A browser tap | Instant | Instant: the refresh fires at 0 s, then one `302` |
| Where the target lives | `Location` only | `Location` of `/get/go` only. No HTML contains it |
| Repoint | Next request | Next tap: `/get/go` is `no-store`, and the cached `/get` page names only `/get/go` |

**If P1 fails** (the loader follows the refresh into TestFlight's page), the operator sets
`GET_PLAIN_AUTO=0`. The page then drops the refresh and keeps its visible **Get Plain** button,
which links to `/get/go`. That is two taps instead of one, and the card is still Plain's. P1 decides
which mode ships, and the doc does not promise one tap before P1 passes.

### 4.3 The routes

**`GET /get`, `HEAD /get`.** `200`, `text/html; charset=utf-8`, rendered once at start with
`html/template` from constants, served from memory. With `GET_PLAIN_AUTO` on and a valid target:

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
<meta http-equiv="refresh" content="0; url=/get/go">
<style>…</style>
</head>
<body><main><h1>Plain</h1><a href="/get/go">Get Plain</a></main></body>
</html>
```

- `GET_PLAIN_AUTO=0`: the same page without the refresh line.
- No valid target: no refresh and no link. The body reads "Plain isn't available yet."
- `/get?…` serves the same bytes. `/get/` gives `308` to `/get`. Another method gives `405`.
- Headers: `Cache-Control: public, max-age=300` (safe, since the page holds no target).

**`GET /get/go`, `HEAD /get/go`.** `302`, `Location: <target>`, `Cache-Control: no-store`, no
body. With no valid target it answers `200` itself with the "Plain isn't available yet." page,
`no-store`, never a redirect, so a cached `/get` cannot loop.

**`GET /get.png`.** A 1200×630 PNG: the paper ground with the app icon and "Plain" in the intro's
New York face. It is made by hand once from `Brand/`, embedded with `//go:embed`, and served with
`Cache-Control: public, max-age=86400`.

**`GET /join`.** A static page, the same for every code. The code is in the fragment, so the
server, Railway's edge, Cloudflare and every log see only `/join`.

- Tags as `/get`, except `og:description` "An invite to Messages." and `og:url`
  `https://plainbrowser.com/join`. Single-use invites then don't look like an app
  recommendation, and no code or handle is in any tag.
- Body: "You're invited to Plain." Then **Get Plain** (`/get/go`), the line "Then come back here
  and tap Open in Plain.", and **Open in Plain**, all full width.
- **Open in Plain** is built by one inline script (allowed by its CSP hash). It reads
  `location.hash`, normalises it by auth §6.3's rules and, only if it passes, sets the href to
  `<scheme>://join#<code>`. `<scheme>` is the environment's app scheme, a server config value
  that is a constant in the page: `plainbrowser` in `prod`, and Plain Dev's own
  `plainbrowser$(PLAIN_BUNDLE_SUFFIX)` scheme (`Plain/Info.plist`) in `dev`. So a dev link never
  opens the TestFlight app. A bad or missing fragment leaves the button out and replaces the
  line with "This invite link is incomplete." The script does nothing else and makes no
  request.
- No meta refresh: the person must choose. `Cache-Control: public, max-age=300` (it is the same
  bytes for everyone).

**`GET /@<handle>`** (plan §7; after the gate lifts this is the Messages share). The handle path
segment must pass auth §6.4 rules 1 to 3 after lowercasing, or the route gives `404`. It is
rendered as text through `html/template`. Tags as `/get` with `og:description` "An invite to
Messages." The same three-part body uses "@ana" in place of "You're invited to Plain." The script
builds `<scheme>://add/<handle>#k=<fp>`, carrying the `k` fragment only if it is 22 base64url
characters (protocol §13's 16 bytes), so key pinning survives the browser-to-app handoff. With no
valid `k`, the link carries none, and the app pins on first use (protocol §5) as for a handle
search. The server never looks the handle up, so the page is the same for taken and free handles
(no oracle). `Cache-Control: public, max-age=300`.

**Headers on every web route** (except `/get/go`'s `no-store`, and the image's cache):

| Header | Value |
|---|---|
| `Content-Security-Policy` | `default-src 'none'; img-src 'self'; style-src 'sha256-…'; script-src 'sha256-…'` (only `/join` and `/@`); `base-uri 'none'; form-action 'none'; frame-ancestors 'none'` |
| `Referrer-Policy` | `no-referrer` |
| `X-Content-Type-Options` | `nosniff` |
| `Set-Cookie` | never |

**The target, `GET_PLAIN_URL`.** It is read at start and parsed with `net/url`. It must be
`https`, with a host exactly `testflight.apple.com` or `apps.apple.com`, no port, no userinfo, no
fragment, no control or space characters, at most 512 bytes, and is used re-serialised. It goes
only into `/get/go`'s `Location`, never into HTML. Nothing in a request can change it.

- **Repoint:** change the Railway variable. Railway redeploys the service (about a minute), and
  the next `/get/go` uses it. Plain's caches never hold it. Previews already drawn in people's
  chats are theirs and do not change, and they show no target anyway. A database row with an
  in-memory cache was considered and rejected: a redeploy is already "at will", and a row would
  add a write path for a value that changes about twice in the product's life.
- **Invalid or unset:** the service still starts, because a link value must never take Messages
  down. It logs `get_url_invalid` once. `/readyz` stays green. `plain-server status` shows
  `get_url: unset` or the host.

**Limits.** The web routes are constants from memory: no database, no disk. Each process applies
a per-address token bucket in memory (120 requests a minute, burst 60, keyed as auth §11's HMAC
of the address). Over it, the route gives `429` with no body. Operations §9's usage alert and the
Railway hard limit stay the cost ceiling.

**Logging.** Operations 9.4 applies: the route template, status and duration only. With the code
in the fragment, no invite code reaches any request line, so neither Plain's logs nor Railway's
HTTP logs can hold one.

## 5. The invited friend: install, first run, the waiting conversation (alpha)

| Step | What happens |
|---|---|
| 1 | Ana taps Invite a Friend and sends the link to Ben. Ben sees Plain's card, "An invite to Messages." |
| 2 | Ben taps it, without Plain. Safari shows `/join`: "You're invited to Plain.", Get Plain, "Then come back here and tap Open in Plain.", Open in Plain |
| 3 | Get Plain, then `/get/go`, then TestFlight: install TestFlight, then Plain (Apple's own two steps). Nothing passes through the install |
| 4a | Ben comes back to the invite (the thread or the Safari tab) and taps Open in Plain. `plainbrowser://join#<code>` opens Plain, which stores the **pending invite** (below) and calls the invite preview once (`POST /v1/invites/preview`, the code in the JSON body, section 6). `valid`: the intro's Messages step (or, after the intro, the Passport screen the chip opens) shows "@ana invited you." in place of "For friends who use Plain." `used` or `expired`: it shows "This invite was already used." or "This invite has expired." (placement §5's wording), and the pending invite is deleted. Preview unreachable: the normal line, and the code is still tried at sign-up |
| 4b | Ben opened Plain from the home screen instead. The intro runs unchanged. Whenever Messages needs an invite (auth §6.3, `invite_required`), the field's placeholder reads "Invite link or code". Its system **Paste** control (`UIPasteControl`, no prompt) accepts the whole link or the code. From a link, the app takes the code from the fragment only if the host is this build's own web host (`plainbrowser.com`, or `dev.plainbrowser.com` in Plain Dev) or the scheme is this build's. Anything else is refused with no request |
| 5 | Continue with Apple or Use a Passkey. The pending code goes with the sign-up (Apple: `POST /auth/signup` with the ticket; passkey: `register/begin`'s `invite_code`). The tap is the consent auth §6.3 asks for |
| 6 | Handle, print, enrollment. Then Done lands in Messages on a new-message composer addressed to @ana: empty, the keyboard down. Nothing reaches the server until Ben sends |

**Landing in the inviter's conversation.** Only the `SignedIn` answer of the call that created
the account (`created: true`) carries `"inviter": {"account_id", "handle"}`. It is null for an
owner-minted code, with the gate off, or when the inviter is gone. The app keeps it in memory
until Done. Then it opens a local composer addressed to that account, exactly what picking @ana
in the new-message picker does. The DM is created, under wire §5's ordinary rules, only when Ben
sends, and only then does `accepted(Ben, Ana)` exist (wire §8). If he leaves without sending,
nothing was made. If the answer was lost, or the account is gone by Done (`GET
/v1/accounts/{id}/devices` says `deleted` or 404), Done ends in the Messages list instead, with
no message. It happens once by construction: no later response carries `inviter`.

**No new trust.** Redemption grants nothing in messaging. A forwarded or intercepted link
(auth §3 accepts that a `plainbrowser://` handler can be hijacked) gets a sign-up and nothing
more. Ben's first message reaches Ana under wire §8's ordinary rules: a request she accepts with
one tap, as for anyone she has not accepted. Ana gets no push and no "joined" line. Plain does
not announce arrivals.

**The pending invite.** It is kept in one Keychain item, this device only, readable while
unlocked, through the allowlisted Keychain file. It is not in a backup and not in `UserDefaults`.
The item holds the code, a random generation id and the arrival time.

- A newer link replaces it with a new generation.
- **Every asynchronous result is bound to its generation.** A preview answer, a sign-up answer
  and the expiry check each carry the generation they read. They draw on screen, or delete the
  item, only if the item still holds that generation, compared and deleted in one Keychain
  operation under the allowlisted file's lock. So an old answer never deletes or relabels a
  newer invite.
- Deleted when sign-up with it succeeds, on a successful sign-in to an existing account, on Sign
  Out, when the preview answers `used` or `expired`, and 7 days after arrival.
- **Not** deleted on `invite_invalid` at sign-up. Auth §6.3 gives that code for passing states
  too (a reservation held by another challenge, an inviter's hold), so the code stays and the
  field shows auth §10's line. The user can try again or paste another.
- The 7 days after arrival are an upper
  bound, since a code lives 7 days from minting (moderation §8). The server refuses an expired
  code anyway.
- It leaves the device only in the preview call and the sign-up call, both with the code in a
  JSON body that is never logged (operations 9.4), never in a URL.
- **Sign-up fences the preview.** When a sign-up starts, any preview still in flight is ignored
  when it answers. The sign-up's own result (its attempt id and account) drives the screens,
  whatever happened to the pending item meanwhile. So a late `used` (the code this sign-up just
  redeemed) cannot undo a successful sign-up.
- Plain Dev and Plain are separate apps with separate Keychain groups and schemes, and each
  environment's pages emit its own scheme (4.3), so dev and prod codes never mix.

**What does not survive, honestly:** if Ben never comes back to the link and never pastes it, he
cannot join during the alpha. Nothing guesses.

## 6. Spec changes this needs (for the lead, after the owner sees this)

| Spec | Change |
|---|---|
| Plan `messages.md` | §4 Discovery: add Settings → About → Share Plain (`/get`) and Messages' Invite a Friend (alpha). §7 Finding friends: Invite a Friend in the alpha, Share My Link after. §9: the web routes set no cookies, and an invite code never reaches the server outside the sign-up and preview calls |
| Placement `messages-placement.md` | §5: Invite a Friend (sheet and picker, states), the Keychain pending invite (replaces "kept in memory" for invites), the early used or expired lines, landing in the inviter's conversation, the invite field's paste. §9: the string and motion rows of section 7. §10: "no share prompts" |
| Auth `messages-auth.md` | §3: the apex serves the web routes, and `api.` serves `/v1` and `/ops` only; pages emit the environment's scheme; the invite link is `https://plainbrowser.com/join#<code>` and `plainbrowser://join#<code>` (was `/join/<code>`). §6.3: the field accepts the link or the code. §9.1: `inviter` in the creating `SignedIn` only |
| Wire `messages-api.md` | §11: the `url` uses the fragment form; `GET /v1/invites/{code}/preview` becomes `POST /v1/invites/preview` with `{"code"}` in the body, so no invite code is ever in a request line (same answers and attempt counting); `GET /v1/invites` adds `mint` (section 2 here). `POST /v1/invites` is already `idem`; confirm a replay answers the same code |
| Moderation `messages-moderation.md` | §8: revoked codes count toward "3 minted in any 7 days" (state it). §11: `/support` is on the apex |
| Operations `messages-operations.md` | §9.2: `plain-server status` shows `get_url`. §11: `GET_PLAIN_URL`, `GET_PLAIN_AUTO`, and the web routes' per-process bucket |
| Protocol, storage | None |
| `docs/ui-reference.md` | Settings: About gains Share Plain |
| `docs/state-rules.md` | Rows for Share Plain and Invite a Friend (section 2) |
| Update intro | None. It is off while the gate is on. If it ships with a pending invite, its step shows the same line |
| `FixedChoices.swift` | `sharePlainURL` (from the build's host), `pendingInviteLifetime = 7 days`, `inviteMintTimeout = 10 s`. Reasons as comments |

## 7. Strings and motion

### String inventory

| Text | Where | Need it answers | Symbol or motion instead? | Final |
|---|---|---|---|---|
| Share Plain | About row | Send the app to someone | `square.and.arrow.up` with the words. The glyph alone reads as "share this page" | **Share Plain** |
| Invite a Friend | Add a Friend row, picker | Bring someone into Messages | `person.badge.plus` with the words | **Invite a Friend** |
| 2 left / None left | Row value | Codes are limited | numericText on change | as written |
| You can invite again on December 9. / You can invite friends from December 11. / You can't invite friends right now. | Footer when disabled | Why it's off, and when | No | as written |
| Creating invite… | Footer while a mint takes over 1 s; VoiceOver at once | It's working | Glyph pulse, too | as written |
| You're offline. / Messages can't be reached right now. | Footer after a failed mint | Why nothing opened | — | Placement §5 |
| @ana invited you. | Intro step, Passport screen | Who, and why this screen now | The handle | as written |
| This invite was already used. / This invite has expired. | Same place, instead | It won't work; ask again | — | as written |
| Invite link or code | Invite field placeholder | What goes here | Paste control | as written |
| Plain · A web browser for iPhone. | `/get` card | What the card is | Icon card | as written |
| Plain · An invite to Messages. | `/join`, `/@` cards | It's an invite, not an ad | Icon card | as written |
| You're invited to Plain. · Get Plain · Then come back here and tap Open in Plain. · Open in Plain | `/join` | What this is; the only way through an install | — | as written |
| This invite link is incomplete. | `/join` without a valid fragment | Honest dead end | — | as written |
| Plain isn't available yet. | `/get` with no target | Honest dead end | — | as written |
| **Cut** | — | No need | — | "Tell a Friend", "Spread the word", "Love Plain?", thanks after sharing, any prefilled message, "Your friend's chat is waiting", "Joined with your invite", "Ask your friend for a new link", "Install TestFlight first" (Apple's page says it) |

### Motion inventory

| State | Shown by | Spring | Haptic | Reduce Motion |
|---|---|---|---|---|
| Share Plain tap | The system share sheet | system | none | system |
| Minting | The glyph pulses (`symbolEffect(.pulse)`), and the footer line after 1 s | — | none | static glyph, footer at once |
| Mint failed | The footer line fades in | `snappy(0.15)` | `failed` | no motion |
| Invite shared | "2 left" ticks to "1 left" after the next read | numericText | none | no motion |
| Invited friend lands | After the print's Done, Messages rises with Ana's conversation already pushed: one motion | intro springs | none | crossfade |

## 8. Signposts, tests and proofs

**Signposts** (plan §8's inventory gains them): `sharePlain` (tap to sheet presented),
`inviteMint` (tap to sheet presented, request included), `inviteLinkOpened` (scheme received to
the step drawn), `inviteLanding` (Done to the inviter's conversation drawn).

**Server tests (Go, `-race`):**
- G1 `/get`: 200, the exact tags, `refresh` to `/get/go`, no target anywhere in the body, the
  headers of 4.3, no `Set-Cookie`. `HEAD` gives the same headers and no body. `/get/` gives 308.
  `POST` gives 405.
- G2 `/get/go`: 302 to the target, `no-store`. Change the config and restart: the next request
  goes to the new target while `/get`'s bytes are unchanged.
- G3 Target validation: http, another host, a port, userinfo, a fragment, a space or CR/LF, 513 bytes, `javascript:`, an IDN look-alike host. Each is refused. The service starts, `/get` shows "Plain isn't available yet." with no refresh and no link, `/get/go` answers 200 with the same page and `no-store` (never a redirect), and one `get_url_invalid` line is logged.
- G4 `GET_PLAIN_AUTO=0`: no refresh line, and the link to `/get/go` stays.
- G5 Host routing: the web routes on `api.` give 404, `/v1/…` on the apex gives 404, an unknown
  `Host` gives 421.
- G6 `/join`: the bytes are identical for any request, and `/join/anything` gives 404. Its script
  (run in a JS test harness) builds the href only for a fragment that passes auth §6.3 and
  leaves the button out otherwise. Covered: `<`, `"`, `%`-encoded separators, a 13-character
  code, lowercase.
- G7 `/@<handle>`: a handle failing rules 1 to 3 gives 404. A valid one is rendered escaped. The
  script carries `k` only when it is 22 base64url characters. No database query happens (a
  database that fails every query still gets 200).
- G8 Sentinel: requests with a sentinel in the path, query, fragment-like text and `Referer`,
  and a preview `POST` with a sentinel code in its body.
  The sentinel appears in no log line.
- G9 Rate bucket: request 121 in a minute from one address gives 429, and another address is
  unaffected.
- G10 `GET /v1/invites` `mint`: allowed with 3 left; after 3 mints `limit` with `next_at` = the
  later of the first expiry and the 7-day window. Revoked codes count in the window. A new
  account is `new`. A held account is `hold` with `next_at` null. A moderator is always allowed.
- G11 `POST /v1/invites` replayed with the same idempotency key, after a commit whose answer
  was dropped, returns the same code and uses one slot.
- G12 Sign-up through an invite: the creating `SignedIn` carries `inviter`, and a second sign-in
  does not. An owner-minted code gives `inviter: null`. No `accepted` row and no push result
  from redemption.

**App tests:**
- A1 (`swift test`) `sharePlainURL` per build host. The activity item source returns the URL and
  metadata, and the HTTP seam records no request.
- A2 Pending invite: stored on a valid scheme, ignored on an invalid one, replaced by a newer
  link, deleted on use, on `used` or `expired` from the preview, on sign-in and Sign Out, at 7 days
  (injected clock), and kept on `invite_invalid`. A sign-up or preview started with generation 1
  while generation 2 arrives deletes and draws nothing. A mint answer arriving after Sign Out, or
  for another attempt, touches no storage. A Plain Dev build refuses a pasted prod link. The
  item survives a relaunch.
- A3 Mint (scripted server): a disabled control during the mint; a replay after a dropped answer
  uses the same key; a 10 s timeout shows the line and drops the key, and the next tap mints with a new one; closing the sheet mid-mint
  presents nothing and the next tap shares the stored code; a cancelled share keeps the code
  and the next tap reuses it with no `POST`; a completed share clears it.
- A4 (UI, `-PlainTestMessages`) About → Share Plain presents the sheet with one URL item. The
  six states of section 2 render in the sheet and the picker, and the picker shows the action
  only after a successful search with no match.
- A5 (UI) Scheme with the intro up: "@ana invited you."; with a `used` preview, the used line;
  sign-up sends the code; Done lands in a composer to @ana and no DM exists until Send. With
  `SignedIn` lost, the list. A preview answering `used` after the sign-up started changes
  nothing on screen.
- A6 Paste in the invite field: a full link, a code with dashes, and junk (refused with no
  request).
- Matrix: `matrix.sh --quick` on About (`se`, `17`, `duo-inner`, `ipad-mini`) and on the Add a
  Friend sheet in each state.

**Proofs** (added to plan §14):
- P1 **Preview.** `https://dev.plainbrowser.com/get` and a `/join#…` link sent in iMessage from an
  iPhone show Plain's title, line and image, not TestFlight's. Checked in WhatsApp and Telegram
  too. If not, set `GET_PLAIN_AUTO=0`, recheck, and record which mode ships.
- P2 **Tap.** On an iPhone without Plain, the card reaches TestFlight in one tap (two with
  `GET_PLAIN_AUTO=0`). On a Mac and on Android it reaches TestFlight's web page.
- P3 **Back from install.** On a clean iPhone, a person not told the steps receives an invite
  link and follows only what the screens say. Pass: they reach Ana's conversation.

## 9. Failure handling

| Case | Behavior |
|---|---|
| Mint offline, 5xx or 10 s | No sheet. The footer names the cause. The key is dropped (section 3, step 4), and the next tap mints with a new key |
| Mint `invite_limit` (raced past the cached value) | The control re-reads `GET /v1/invites` and shows its state |
| Stored unshared code no longer `valid` (used by someone it reached, expired, revoked) | Dropped, and the tap mints |
| `plainbrowser://join` with a malformed fragment | Ignored. Nothing is stored, and Plain opens normally |
| Preview fails | The normal line. The code is tried at sign-up, where `invite_invalid` says "That invite code doesn't work." (auth §10). The code is kept (section 5) |
| Inviter deleted, before or after redemption | Redemption refuses (auth §6.3), or `inviter` is null, or the account is gone by Done: the list |
| `/get` target unset or invalid | Section 4.3 |

## 10. Privacy and policy

- Share Plain makes no request and reads nothing: no contacts, no pasteboard, no tracking. The
  `/get` link has no referral code, so the server cannot tell who shared it.
- An invite code reaches the server only in the app's preview and sign-up calls, as auth §6.3
  already has it. The web routes never see it (it is in the fragment). The server can link a
  code to its inviter, which it already does for the gate (`invited_by`, moderation §8).
- The web routes set no cookies, load nothing from other hosts and log only route templates
  (operations 9.4). Plan §3.1's promise is unchanged: these requests come only from people who
  open Plain's own links, never from browsing.
- App Review: user-initiated, per person, through the system share sheet, with no Contacts
  access (5.1.1(iii), 5.1.2(v)). TCPA: Plain sends no message itself.

## Open questions for the owner

None. Two choices are made here that the owner may revisit cheaply:

1. **The link alone, no prefilled message** (section 3). The alternative is "Plain, a web browser
   for iPhone." before the link.
2. **Share Plain only in About** (plus Messages' invite in the alpha). The alternative is
   another top-level Settings row.

## Review history

- Draft 1, 2026-12-04. Scope changed twice by the owner that day: phone-number accounts were
  researched (providers, SMS pumping, reverse SMS, contact discovery), then dropped. This doc
  replaces `messages-phone.md`.
- Codex round 1, 2026-12-04: adversarial 10 blocking, 2 polish; UX 5 blocking, 3 polish. All
  taken in draft 2:
  - The code moved into the URL fragment, so no server or log sees it.
  - The target lives only in a `302` at `/get/go`, never in HTML, and a repoint is immediate.
  - The no-refresh fallback is still a server redirect.
  - Mint reuse replaces delete-on-cancel (the weekly limit is untouched), plus idempotent retries
    and bounded, context-bound minting.
  - Redemption grants no acceptance, and the "joined" row and `invite_used` were dropped.
  - `inviter` appears only in the creating response.
  - The pending invite is a Keychain item with generations.
  - Strict target, code and handle validation, security headers on every web route, a
    per-address bucket, and `k` carried for friend links.
  - UX: the one-line return instruction on `/join`, paste of a whole link, early used or expired
    lines, a "Creating invite…" state, picker and disabled-state rules, and an invite-specific
    card line.
- Codex round 2, 2026-12-04: 8 blocking, 1 polish. All taken in draft 3:
  - Landing opens a local composer, and no DM or acceptance exists until Ben sends.
  - Mint idempotency is per attempt (one retry, 10 s), with the one-lost-code limit stated.
  - A valid unshared code stays shareable when `allowed` is false.
  - Every pending-invite and mint result is bound to its generation, account and attempt.
  - `invite_invalid` no longer deletes the pending code.
  - Each environment's pages emit its own app scheme, and pasted links are checked against the
    build.
  - `/ops` stays on the API host.
  - `/get/go` with no target answers the unavailable page itself.
- Codex round 3 (the last), 2026-12-04: 3 blocking, 0 polish. All taken:
  - Tests G3 and A3 and section 9 now match draft 3 (no redirect when the target is unset; the
    mint key is dropped at the timeout).
  - Sign-up fences any preview still in flight.
  - The invite preview moves to a `POST` body, so no code is ever in a request line.

  These three fixes were not reviewed again.
