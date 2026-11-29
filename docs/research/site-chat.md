# Site chat: research and plan

Status: plan, not started. Branch `site-chat`. Written 2026-11-29 from four research passes (the
code, backend cost, prior art, creation and sharing). Sources are linked where a fact is not
obvious; "unverified" marks what nobody could confirm.

## 1. What it is

A public conversation attached to a website, inside Plain.

- A **site thread** belongs to a site (`nytimes.com`). A **page thread** belongs to one page of it.
- A thread exists only once a person starts it. Nothing is stored for pages nobody talks on.
- On a page with no thread, Plain offers to start one. After the first post it offers a link to
  share, so friends can come and reply.
- Reading needs no account. Posting needs a Plain identity: a handle, signed in with Apple, a
  passkey or Google.
- Later phases: reply notifications, Plain in the share sheet, a count of people in the thread,
  direct messages.

## 2. What the research changes in the idea

| Idea | Finding | Plan |
|---|---|---|
| Live chat per URL | About ten browser extensions tried it; none caught on. Three old chat lines look dead; dated notes look like a guestbook. | Messages are permanent notes, newest first, replies one level deep. While the thread is open they arrive live, so it feels like chat when people are there. |
| Sign-in during onboarding | App Store 5.1.1(v): no forced login for features that do not need one. Plain's own intro rules bar setup steps (`docs/decisions.md`, "Setup steps in the intro"). | Sign in at the first post. The intro may show the feature, never ask for an account. |
| Show who is online on a page | Needs every page visit reported to the server. Named presence shows a stalker what someone reads. | A count of people who have the thread open ("3 here"). No names. Never in private tabs. |
| Universal links for share links | Apple ignores them for apps with the default-browser entitlement, which Plain has applied for ([Apple](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser)). | A share link is a small web page per thread on our domain. Plain recognises its own domain when it loads one. |
| DMs to keep sharing in the app | Friends are mostly not on Plain yet; only the system share sheet reaches them. DMs add push, people search, message requests and reporting duties. | Phase 5. The data model is DM-ready from phase 1. |
| Managed chat service | Stream is about $8.6k a month at 100k users. | Own server on Cloudflare, about $5 a month flat. |

Every earlier product of this kind died of one of three things: empty rooms (Google Sidewiki),
toxic posters (Gab Dissenter, pulled from the stores within two months), or site-owner backlash
(Genius, Third Voice). Section 8 answers each.

## 3. Conflicts with Plain's written rules

These need the owner's decision before code lands (section 12).

1. `docs/privacy.md` says Plain has "no account, analytics, tracking, or advertising, and no
   server of its own". Chat ends the account and server claims. The file is rewritten, and the
   new promise is: "Plain never tells its server which pages you visit. It contacts the server
   only when you open chat, and then names the site, not the page."
2. No badges (`docs/ui-reference.md`). No unread or message count on any control.
3. The page sheet's tiles are full (three slots shared by Find, Reader, Summarize, Translate).
   Chat is a row, not a tile.
4. Plain keys a site by host today (`NavigationRules.siteKey`); there is no public suffix list, so
   `alice.github.io` and `github.io` cannot be told apart. Chat adds the list.
5. `scripts/lib/check-isolation.zsh` allows Keychain calls in no file. Storing a session needs one
   allowlisted file routed through `TestIsolation`.
6. Settings rows are fixed. Chat adds one row, Account, shown only while signed in. No on/off
   switch for chat: it costs nothing and sends nothing until opened.

## 4. Product shape

### Entry point

- A **Chat** row in the page sheet (`PageSheet`), on eligible pages only. Decided in
  `ControlRules` like every other item, tested in `ControlRulesTests`.
- Nothing in the pill and nothing in the bar. No badge.
- On the Duo's inner screen: a fourth side pane section beside Reader, Find and History
  (`SidePaneSection`), following the focused page through `pageDidChange()`.
- Hidden in private tabs, on ineligible pages (section 6), and where the feature is blocked by
  region or age.

### The sheet

- A sheet with medium and large detents, the page still visible and scrollable above the medium
  detent (`largestUndimmedDetentIdentifier = .medium`).
- Opens on this page's thread when it has one. Otherwise on the site's threads, each labelled
  with its page title; a tap opens that page.
- A "This Page / Whole Site" control only when both have content.
- Empty state: one sentence and one button (`PaperEmptyState`): "Nobody has talked about this
  page yet." / Start a Thread.
- Composer pinned to the bottom, 500 characters, text only. Send shows only with text.
- Each message: handle, age, text. Long press: Reply, Report, Mute, Hide, and Delete on one's own.
- Header line on every thread: "Not affiliated with example.com."
- "3 here" in the header while two or more people have the thread open (phase 3).

### Identity ("passport")

- Asked at the first tap on the composer, never when the sheet opens.
- Sign in with Apple and passkey first; Google through the system sign-in sheet.
- Then a handle, with a suggestion and a live availability check. Fixed for 30 days after a change.
- One identity for the whole app, across profiles. Profiles separate website logins, not the
  person.
- Account screen in Settings: handle, Your Threads, blocked people, Sign Out, Delete Account.

### Sharing

- After a user's first message in a thread, one inline card, once: "Invite people to this
  thread", with Share and Copy Link. No modal.
- The link is `https://<domain>/t/<id>`, a random 10-character id.
- A friend with Plain as default browser: the link loads in Plain, which recognises its own
  domain, loads the original page and opens the thread over it.
- A friend with Plain but another default browser: the web page shows a Smart App Banner and an
  "Open in Plain" button (`plainbrowser://t/<id>`).
- A friend without Plain: a read-only web page with the messages, a link to the original page and
  an App Store button. It copies the invite; Plain's first launch offers "Paste Invite"
  (`UIPasteControl`, no permission alert).
- Link previews carry the site, page title and a count, never message text.

### Visibility

- A new thread is reachable at once by its link and on its exact page.
- It is listed in the site's room only after a second person posts. One person cannot fill a
  site's room alone.
- Threads on person pages (social profiles) are never listed.

## 5. Privacy design

- No request on navigation, ever. The server is contacted when the user opens chat.
- That request is `GET /s/{site}`: it names the site only. The answer holds the site thread, the
  listed page threads, and the hash of every live page thread on the site. The app hashes its own
  page key and matches on the device, so the server does not learn the page.
- Opening a thread is a request by thread id.
- The server keeps no IP logs for reads.
- Private tabs: no row, no request, no cache.
- Clear History and Data removes the local chat cache (`LiveBrowsingDataClearer`).
- Phase 4 hint ("this site has threads") uses a downloaded list of active sites checked on the
  device (about 120 KB per 100k sites), not a lookup.

## 6. Thread keys and eligibility

Pure rules in `BrowserCore`, tested on macOS.

**Site key.** The registrable domain from the bundled Public Suffix List (private section
included), lowercased, punycode, plus Plain's own short list of hosted platforms the list misses
(`substack.com`, `medium.com`, `wordpress.com`, `tumblr.com`, and `news.ycombinator.com`). Never a
path: `github.com` is one site and a repository is a page of it. The site key is sent when the
user opens chat, before any confirmation, so it must never carry anything private: a host whose
suffix is not an explicit rule of the list (`payroll.corp`), a tunnel or preview host
(`*.ngrok-free.app`), or a tenant label that reads as a random token gets no chat at all.

**Page key.** http and https equal; default port dropped; `www.`, `m.`, `mobile.`, `amp.` stripped
above the site boundary; AMP caches unwrapped; trailing slash stripped; fragment dropped unless it
is a hash route (`#/`, `#!`); tracking parameters dropped; identity parameters kept, sorted: a
per-site table (YouTube `v`) and a short list of common names (`id`, `p`, `t`, `title`, ...). A
script-like page (`index.php`, `viewtopic.php`) with other parameters is site only, since its
identity cannot be told. `rel=canonical`, read from the page, is preferred when it points to the
same site and not to the homepage from a deeper page. The key is
`sha256(site + "\n" + pageKey)`.

**What the rules are, and are not.** They are a filter for the obvious, not permission to
publish. Permission is the user's: before a page thread starts, the sheet shows the exact address
that becomes public. The rules lean to "site thread only", but not so far that ordinary articles
and documentation pages lose their threads; both directions are tested against real addresses.

**No thread at all.** Not http(s); IP literals, `localhost`, `.local`, `.lan`, `.internal`,
`.home.arpa`, `*.ts.net`, single-label hosts, unknown suffixes, tunnel and preview hosts, opaque
tenant labels; non-default ports; credentials in the address; sites that opted out; private tabs.
Adult-category sites are blocked by the server's list.

**Site thread only, no page thread.** A first path segment that is an account, sign-in, share or
personal route (`/account`, `/login`, `/inbox`, `/checkout`, `/admin`, `/share`, `/feed`); search
results; pages with a password field; secret-named parameters; opaque token-like segments or
values (random letters and digits, hex, UUIDs), judged so that long ordinary words
(`encodeURIComponent`) still pass; known share-link routes (Docs, Drive, Dropbox); a path that
begins with `//`; an address over 8 KB.

**Edge cases.** Key on the final URL after redirects. Single-page apps: recompute on history
changes. A removed page keeps its thread, with a note. Keys longer than 2 KB are refused.

## 7. Server

All on Cloudflare. Code in `server/` in this repo (TypeScript, Workers), AGPL like the app.

| Piece | Choice | Why |
|---|---|---|
| Compute | Workers Paid, $5 a month minimum | 10M requests included; no servers to run |
| Durable data | D1 (SQLite): users, identities, threads, messages, members, blocks, reports, push tokens | "Your threads" across sites, the web page per thread and DMs all need cross-site queries |
| Live fan-out | One Durable Object per site, WebSocket Hibernation | An empty room costs nothing; idle sockets bill no time; one writer per site removes create races and holds exact rate counters |
| Transport | History by plain GET, then `URLSessionWebSocketTask` while the thread is open | Cheaper and more live than polling; server-sent events would bill the whole connection |
| Web pages | `/t/<id>` rendered by the Worker with Open Graph tags | Share links for everyone |
| Files | R2 for the active-site list (phase 4) | Free egress |
| Moderation | OpenAI moderation endpoint, free, called before publish with an 800 ms timeout | Perspective API shuts down 2026-12-31 |

Estimated cost: $5 a month from 0 to 100k monthly users, assuming 10% open chat daily for five
minutes and post once. Extra: a domain (about $10 a year).

**Schema.** As researched: `threads(id, kind site|page|dm, site, path_key, url_hash unique,
display_url, title, listed, visibility, state, created_by, last_seq, msg_count, poster_count)`,
`messages(thread_id, seq, author_id, client_id, body, deleted_at)` with a unique
`(author_id, client_id)` so a retry never double-posts, `members(thread_id, user_id, role,
last_read_seq, muted, left_at)`. `kind` and `visibility` exist from the start, and every read
checks membership for non-public threads, so DMs slot in later.

**Create.** In one transaction: insert the thread `ON CONFLICT DO NOTHING`, read it back by hash,
bump the counter, insert the first message. Two people starting the same page land in one thread.

**Auth, self-built, $0.**
- Sign in with Apple: `ASAuthorizationAppleIDProvider` with a nonce; the server verifies the
  token against Apple's keys and keeps the refresh token to revoke on account deletion.
- Passkeys: `ASAuthorizationPlatformPublicKeyCredentialProvider`, `webcredentials:<domain>`
  associated domain, `@simplewebauthn/server` on the Worker. This is separate from
  `FixedChoices.passkeysEnabled`, which is about web pages.
- Google: `ASWebAuthenticationSession` with PKCE, no SDK. Unverified whether Google still accepts
  the iOS redirect scheme; spike first, fall back to the GoogleSignIn SDK (Apache-2.0).
- Both bundle ids (release and `.dev`) need the capabilities.

## 8. Safety and law

Answers to the three killers, built for one person to run.

**Toxic posters.**
- Text only. Links are plain text, not tappable, for new accounts. No images, profiles or
  follower graph.
- Limits, kept in the site's Durable Object: one post per 3 s per room; accounts under 24 hours
  one post per 30 s and 20 a day; threads created per account per day capped; slow mode when a
  room spikes.
- A message hides behind a tap after N reports, pending review. A person-page thread hides after
  one.
- Messages with phone, address or email patterns wait for review.
- Block and mute apply everywhere from one tap.
- App Attest at sign-up (unverified effort: one to two days on Workers).

**Site-owner backlash.**
- Nothing is ever drawn on or in the page. Chat is Plain's own sheet.
- Opt-out from day one: `<meta name="plain-chat" content="off">`, read on the device, and an
  email address answered within 48 hours that adds the site to the server's block list.
- Domain-like handles are reserved.

**Empty rooms.** See section 9, phases 2 to 4: share links, reply notifications, then read-only
links to existing Hacker News and Lobsters discussion of the page.

**App Store.**
- 1.2 (user content): filter, report with timely response, block, published contact. All in
  phase 2. The "random or anonymous chat" clause is the risk; signed-in handles and working
  moderation are the answer. A demo account for review.
- 4.8: Google requires Sign in with Apple beside it. 5.1.1(v): account deletion in the app, which
  tombstones the user's messages, deletes threads only they posted in, and revokes Apple tokens.
- Age rating: the 2026 questionnaire asks about user content. Unverified where Plain lands; it is
  already 16+ for unrestricted web access.
- A privacy manifest and new App Store privacy labels (there is no `PrivacyInfo.xcprivacy` today).

**Law (confirm with a lawyer before launch).**
- US: apparent child abuse material must be reported to NCMEC (18 U.S.C. 2258A). Register before
  launch. Text only keeps this risk low.
- EU Digital Services Act: a contact point, terms, notice-and-action and reasons for removals
  apply to every host. A provider outside the EU needs a legal representative there (cost
  unverified).
- UK Online Safety Act: an illegal-content risk assessment.
- Posting may need an age check where state law requires it (Declared Age Range API).

## 9. Phases

Each phase lands on `dev` through the loop in `docs/workflow.md` (implement, verify on the
device, two Codex reviews, perf gate, `matrix.sh --quick`).

**Phase 0: decisions and spikes.** No user-visible change.
- Owner decisions in section 12. Domain, Cloudflare account, Apple capabilities for both bundle
  ids.
- Spikes: Google sign-in without the SDK; APNs from a deployed Worker over HTTP/2; a Durable
  Object waking from hibernation (latency undocumented).
- Rewrite `docs/privacy.md`; terms and contact page; decisions recorded in `docs/decisions.md`
  (server, Cloudflare, Public Suffix List licence MPL-2.0, server packages).

**Phase 1: read path.**
- Server: schema, `GET /s/{site}`, `GET /t/{id}`, thread history, the web page per thread.
- App: thread keys and eligibility (`BrowserCore`), the client behind a seam like `HTTPLoading`
  (`SuggestionClient` is the template), the Chat row, the sheet, read-only. Test data seeded on
  the server.

**Phase 2: identity and posting.** First TestFlight with chat.
- Sign in with Apple and passkeys, handle, session in the Keychain.
- Create thread, post, reply, live updates over WebSocket, delete own message.
- Report, block, mute, moderation filter, rate limits, site opt-out, the review queue (a private
  page for the owner).
- Share card and link handling (`plainbrowser://t/<id>`, own-domain links, Paste Invite).
- Account screen and account deletion.

**Phase 3: coming back.**
- Your Threads with unread state.
- Reply notifications (APNs, one per thread per few minutes, asked after the first post).
- "N here" count.
- Share extension "Plain": takes a link from any app, shows the thread's status, posts a note or
  copies the thread link. It posts in the extension when signed in; otherwise it saves a draft
  the app shows on next open (an extension cannot open its app in any supported way). Shared
  Keychain group and the existing App Group. Under 120 MB, no web view.
- Google sign-in, if the spike passed.

**Phase 4: quiet rooms.**
- Downloaded active-site list, and a text hint in the Chat row ("4 this week"), never a badge.
- "Elsewhere": read-only Hacker News (Algolia) and Lobsters links for the page, fetched only when
  the sheet opens. Reddit is closed to this use.
- A demo card in the intro's "What's inside" step.

**Phase 5: direct messages.**
- A DM is a private thread with two members. Found by exact handle, "people in this thread", or
  an invite link. A stranger's first message is a request: text only, one message until accepted.
- Push is required. Not end-to-end encrypted at first, and the app says so.
- Share sheet's top row: donate `INSendMessageIntent` for DMs and followed threads.
- Optional named presence, off by default, posters only.

**Left out on purpose:** images and media, voting, profiles, followers, mentions, middle path
levels, replying from the web, App Clip, universal links, federation.

## 10. Where it goes in the code

| Layer | New | Notes |
|---|---|---|
| `BrowserCore` | `ChatKey` (site and page keys, eligibility), `ChatRules`, entries in `ControlRules` and `FixedChoices` ("Chat" section), value types | Foundation only; all limits and intervals are fixed choices with reasons |
| `Storage` | Migration `v13.chat`: cached threads and messages, drafts, the send queue; main database only | Cleared by Clear History and Data |
| New engine target `Chat` | `ChatClient` (actor, `HTTPLoading` seam, ephemeral session), `ChatSocket` (`URLSessionWebSocketTask`), `ChatSession` (Keychain, the one allowlisted file), `ScriptedChat` for tests | Imports BrowserCore and Storage; no UIKit |
| `FeatureUI` | `ChatView`, `ChatModel` (`@Observable`, redraws batched like `SummaryScreenModel`), `AccountView`, store protocols in `Stores.swift` | SwiftUI: a sheet is a low-frequency screen, as History and the summary sheet are |
| `ShellUI` | `FeatureSheets.chat`, `BrowserViewController+Chat` (row, presenting, link handling, sign-in anchors), a `SidePaneSection.chat` | The shell passes the page's URL; chat never touches a web view |
| `PerfSignposts` | `chat.open`, `chat.load`, `chat.post`, `chat.signIn`, `chat.share` | Every user-visible interaction |
| App target | Associated domains, Sign in with Apple, Keychain group, push (phase 3); `PlainShare` extension target (phase 3) | `project.yml`, both bundle ids |
| `server/` | Worker, Durable Object, D1 migrations, tests | Deployed with wrangler; its own README |

**Performance.** Chat does nothing at launch or on page load: no request, no socket, no decode.
Launch, link paint and memory budgets must not move. The client is created on first open. All
network, decoding and database work is off the main thread. A new budget, `chatOpenMs` (row tap
to first messages on screen), goes in `perf/budgets.json` with its test and perf-log column.

**Tests.** Key and eligibility rules, client decoding and the model on macOS with fakes. UI tests
with `-PlainTestChat` (a scripted client, no real server), isolated identity. The server has its
own tests with Miniflare. The share extension and people-row suggestions are tested on the device
only.

## 11. Risks

1. **App Review** on user content and "anonymous chat". Mitigated by sign-in, moderation, a demo
   account, no threads on adult sites. No precedent found either way.
2. **Moderation and legal load on one person.** Mitigated by text only, limits, report-to-hide.
   Still real work every week once people use it.
3. **Empty rooms.** The share loop is the bet; phase 4 is the fallback.
4. **Trust.** A browser with a chat server reads as tracking. The site-only, on-tap design must
   stay true and be stated plainly.
5. **Cloudflare lock-in.** Durable Objects have no portable equivalent. D1 holds the data in
   plain SQLite, so the data can move; the live layer would be rewritten.

## 12. Decisions for the owner

Recommended answers first.

1. Change the privacy promise as in section 3? **Yes, with the new sentence.**
2. Sign in at first post, not in onboarding? **Yes.**
3. Notes that update live, not a pure chat stream? **Yes.**
4. The feature's name in the interface. **"Chat".** ("Threads" is Meta's product name.)
5. The domain for the server and share links. **Needs a name from the owner.**
6. Google sign-in in phase 3, after Apple and passkeys? **Yes.**
7. Server code in this repo under AGPL? **Yes.**
8. No threads on adult-category sites? **Yes.**
9. A lawyer's read of section 8 before the first public build? **Yes.**
