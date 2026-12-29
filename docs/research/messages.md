# Messages: research and plan

**Built:** Messages shipped to TestFlight from `dev` (owner approval 2026-12-06,
`docs/decisions.md`, "Messages' intro steps ship in TestFlight"). The specs `docs/messages-*.md`
and `docs/decisions.md` hold what was built; where this plan differs, they win.

Original status: plan, revision 3, not started. Branch `messages` (worktree `~/plainbrowser.messages`).
Written 2026-12-04 from seven research passes (the code, the messaging stack, platform data
rules, live endpoint checks, a WebKit playback test, chat expectations and sign-up, hosting and
auth) and one adversarial Codex review (section 16). Facts carry a source link; "unverified"
marks what nobody could confirm. Section 14 lists what must be proven, and section 13 the specs
that must be written, before code lands.

## 1. What it is

Direct messages and group chats between people who use Plain.

- The reason it exists: a friend left Instagram, and sharing posts in the group became painful.
  In Plain, a shared post arrives as a native card. Tapping it opens the post in a new tab that
  looks and moves like the platform's own app, with no login wall and no "open the app" prompt.
- It is a full messenger, not a link drop: groups, replies, reactions, edits, photos, read
  states, notifications with inline reply (section 5).
- Messages are end-to-end encrypted. The server relays sealed envelopes and cannot read them.
- An account is one tap (Sign in with Apple or a passkey) and a handle. The result is a Plain
  Passport: a card that is also your add-a-friend code (section 7).
- Browsing never needs an account. Only Messages does.

## 2. Bottom line of the research

| Question | Answer |
|---|---|
| Can a shared Instagram post look native? | Yes, as a card. The sender's phone reads the post's public Open Graph tags and sends the caption, author and image inside the encrypted message. The recipient never touches Instagram to see the card. |
| Can the opened post look native? | Mostly. Plain's native frame (author header, actions, gestures) around Instagram's official embed, unmodified. In the WebKit test the embed played a reel inline, logged out, with no wall. |
| Can Plain play Instagram reels in its own player? | No. The video link exists only in the embed's private JSON, Meta's terms forbid extracting it, and it expires in about two days. Every project that tried broke or was blocked (Bibliogram, InstaFix). |
| Which platforms feel near-native? | Section 6: about fifteen with official embeds (Instagram, TikTok, YouTube, X, Threads, Bluesky, Vimeo, Reddit, Spotify and more). |
| Go or Rust? | Go (owner, 2026-12-04: no TypeScript; type-safe, thread-safe languages). Go's standard library has the HTTP/2 server and client, TLS, crypto and JSON this needs, so the server has one dependency, the Postgres driver. A Rust server needs tokio, hyper, rustls and serde, over a hundred crates. Either holds 100k users on one small machine. |
| Hosting | Railway: the Go service, managed Postgres with point-in-time recovery, and a storage bucket with free egress. About $5 a month to 1k users; about $55 to $65 at 10k with photos and video (section 8). |
| Auth | Self-built Sign in with Apple and passkeys in the Go server: no SDK, no vendor, $0. Its contract is written and attacked before code (section 13). |
| Encryption | End-to-end from version 1, iMessage's proven shape: each message sealed separately to every recipient device with CryptoKit's HPKE. No group key protocol to invent. |
| Dependencies | None in the app. One on the server: `pgx`, the Postgres driver. |
| No server at all? | Not possible with reliable delivery on iOS (section 8). The server is a mailman: it holds sealed envelopes until delivered, and every phone keeps its own chats. |

## 3. Owner decisions

Recommended answers first. Owner answers of 2026-12-04 are marked **Decided**.

1. **Privacy promise.** `docs/privacy.md:3` says Plain has "no account ... and no server of its
   own". Messages ends both claims. New promise: "Plain has a server only for Messages and Site
   Comments. Your messages are end-to-end encrypted: the server cannot read them, except a
   conversation you choose to report. Link cards are built on your phone. Plain never tells its
   server which pages you visit. When you open Site Comments, Plain asks for that site's comments
   by the site's name only, without your account, and keeps no record of the request."
   **Decided (2026-12-04): yes, this text.** The Site Comments sentences were added the same day
   (owner; `docs/research/site-comments.md` §5).
2. **Site chat.** Decided (owner, 2026-12-04): Messages is its evolution; site chat may never
   ship and constrains nothing here. (Section 11.)
3. **End-to-end encryption in version 1**, in the per-device design of section 8, with an
   external review of the written protocol before any public build. **Decided (2026-12-04): yes.** The alternative,
   TLS only at first, saves about two weeks now and costs a migration and a trust story later.
4. **Unread state.** Plain's rule is no badges (`docs/ui-reference.md:96`). A messenger without
   unread state feels broken. Proposal: the app icon carries the system badge (iOS's, not
   Plain's chrome); inside Plain, unread shows only where Messages lives: the Messages chip's
   caption reads "2 new" in text, and unread rows are bold. No badge on the pill, the bar or any
   page control. **Decided (2026-12-04): yes, as described.** The badge and the caption count
   unread messages (owner, same day); the server computes the badge and sends it in every alert.
5. **Name.** **Decided (2026-12-04): "Messages"** in the interface. Notifications show the app as
   Plain (iOS sets that) and the conversation's name as their title.
6. **Server language.** Decided (owner, 2026-12-04): no TypeScript; Go or Rust. **Go**, for the
   standard library (section 8). Rust would give compile-time race freedom at the cost of a
   large crate tree; Go gets most of the safety from one owner per piece of state and the race
   detector in every test run.
7. **The domain** for the server, passkeys, links and the Passport code. **Decided (2026-12-04):
   `plainbrowser.com`**, a new domain the owner buys (whois showed it free that day). Server at
   `api.plainbrowser.com`; links and passkeys on `plainbrowser.com` (`/@handle`).
8. **A lawyer's read** of sections 6 (card data) and 10 before the first public build. **Yes.**
9. **Updaters.** **Decided (owner, 2026-12-04):** people who finished the intro before Messages
   see the intro's Messages step once, alone, at a calm startup; the new-user intro is not
   changed. Later that day the owner made this a reusable update intro ("what's new" screen):
   one per feature the owner orders, never for every feature and never on the lead's initiative,
   each seen once per device by id, a new user's onboarding marking the current one seen. The
   2026-12-02 rule "never a what's-new screen" now reads "only owner-ordered update intros".
   Messages is the first (`messages-2026-12`). Plans: `docs/research/update-intro.md` (the
   mechanism) and `docs/research/messages-update-intro.md` (Messages).

**Lead decisions, 2026-12-04** (made while the specs were reconciled; the owner may revisit):

- **Delete Account leaves delivered messages on friends' phones** ("Friends keep their copies.").
  Only a message signed by its sender may erase history, never the server's word (section 9).
- **After a forced sign-in** (a session that ended, a server restore) a phone returns as a new
  device, and friends see "added a device" and "removed a device" for that person. That is fine.
- **Moderation in the alpha:** a report reaches the owner as a "New report" push and is read with
  a server command, not email; the account ban is in phase 1, the rest of the sanction ladder in
  phase 2 (section 10).

## 4. Product shape

### Where Messages lives

The full UX plan, with flows, states, permissions, the string and motion inventories and the
layout measurements, is `docs/research/messages-placement.md`. In short:

- **Page sheet:** a "Messages" chip among the app's places (History, Reading List, Favorites,
  Settings), shown to everyone. Signed in, it opens Messages, with a "2 new" caption when
  something is unread. Signed out, it opens the Passport screen (sign in or create); nothing else
  in Plain mentions an account. Decided in `ControlRules`.
- **Send row:** in the page sheet, up to four recent people; a tap opens a small composer
  addressed to that person with the page's card and an explicit Send. Dropped first when the
  sheet runs out of height.
- **Duo inner screen and iPad:** a side pane section beside Reader, Find and History. On phones,
  Messages is a full-screen paper surface.
- **Notifications:** system notifications while Plain is in the background; none while Plain is
  open (no banner, no sound). Tap opens the conversation; inline reply from the lock screen.
- **Sending a page:** the page sheet's Share tile opens the share sheet, whose "Send in Plain"
  action opens the composer. Donated `INSendMessageIntent`s make recent conversations eligible
  for the system's people row; iOS decides whether they show.
- **Sharing from any app:** the Share extension "Plain" appears in every app's share sheet and
  takes links, text, photos and videos (UX plan §4). It ships in the first build.
- **Discovery:** the always-visible chip and an optional Passport step in the intro; updaters see
  that step once on its own, as the first update intro (decision 9). No tips, no prompts elsewhere.
- No setting. Signed out, Messages does no network work. Signed in, it does no work at launch;
  after the first frame, once idle, the app asks the server for an unread summary (one small
  request) so unread state is right even when a push was dropped (section 8).

### Screens

- **Conversation list:** pinned conversations as large avatars on top, then rows by recency
  with a one-line preview, bold when unread. Swipe actions: Pin, Mute, Mark Unread, Delete.
  Search on pull-down. New Message button. Requests as one row on top when any wait.
- **Conversation:** full-screen UIKit, pushed from the list, edge-swipe back. Bubbles, day
  separators, the composer riding the keyboard, swipe a bubble to reply, swipe the list left for
  timestamps, long press for the reaction bar and actions, a scroll-to-bottom button that counts
  new messages below. Every gesture has a menu or VoiceOver action as its alternative.
- **Group info** and **person info:** a sheet with medium and large detents.
- **Passport:** section 7.
- Empty states follow `docs/state-rules.md:550-568`: one sentence, one button.

### Opening a shared post

**Owner decision (2026-12-05): a platform with a good mobile web player opens its own page.**
YouTube's mobile site plays well with no wall, so a YouTube card opens the real
`m.youtube.com` page in the child tab, with no post frame around it. The post frame below
stays for platforms whose own pages wall or push their app (Instagram, TikTok, X). A
platform moves to "own page" only after a device check shows its page plays signed out with
no wall or app prompt. The card, the child tab, its Back rule and the zoom are the same
either way.


The owner's ask: a shared link opens in a new tab, and that tab feels like the platform's app.

- **A child tab.** Tapping a card opens a new tab whose opener is the conversation (a typed
  return destination: conversation id and message id). On its first page, Back and the edge
  swipe close the tab and reopen the conversation at that message, as every link-opened tab
  already does (`docs/state-rules.md:661`). If the conversation is gone, Back closes the tab and
  shows the Messages list.
- **The motion is Plain's own.** Tabs are pooled views attached to panes, not pushed view
  controllers, so iOS's zoom transition does not apply. The card zooms into the tab with the
  tab switcher's card-to-tab zoom, and Back zooms the tab back into the card (or fades when the
  card has scrolled away or was deleted).
- **The post frame.** The tab shows Plain's frame around the official embed: the platform's
  mark and the author's name and avatar, the embed on a black or paper ground, and a bottom row:
  Reply (back to the conversation with the post quoted), Send (to another conversation), and
  "Open on <platform>" (the full site, in this tab).
- **Trust.** The platform mark comes from Plain's own URL recognizer, never from the card. The
  author name and avatar come from the card, which the sender built, so they render as plain
  text and image inside the frame, never as Plain's chrome or an address.
- **Address and origin.** The address field shows the post's real address
  (`instagram.com/p/...`). The page underneath is Plain's local host page; Copy Link and Share
  give the real address; Reload reloads the embed; restoring the tab after a relaunch restores
  the frame from the stored card and URL. Page controls that need a real page (Reader, Find,
  Translate, Hide Items, Site Settings) are absent in the frame and return once the user goes to
  the full site.
- **Leaving the embed.** Links that leave it ("View more on Instagram", the author) open the full
  site in the same tab through Plain's normal navigation, so Back returns to the frame.
  Instagram's full site then shows its "Open Instagram" modal; the user closes it with one tap.
  Plain does not script it away.
- **No preloading.** Nothing loads from a platform until the user opens that post. In a
  conversation with several videos, swipe up in the frame for the next shared video
  (Reels-style, phase 3): the card's image shows at once and the embed loads when the swipe
  settles. At most two embed web views live at once.
- **Unmodified.** The embed is never restyled, hidden or scripted. Meta's oEmbed terms forbid
  "manipulating" it; YouTube's player rules forbid overlays. The frame sits around it, never on
  it.

### The card

Drawn natively in the bubble from data in the message. Every field except the address and the
platform is optional.

- Platform mark, author avatar, name and handle.
- The image at its real aspect ratio, a play glyph for videos (with the length when known), a
  page dot row for carousels when known.
- The card is ready when its text is (platform, author, caption): it shows then, with the
  picture's place kept from the card's data, and the picture fades in when it lands
  (`Motion.crossfadeDuration`). The card never moves when its picture arrives.
- The caption, three lines.
- Long press: Open, Open on <platform>, Copy Link, Reply, React.
- When nothing can be read (a private or deleted post, a blocked fetch): the platform mark, the
  address and "Instagram post". Opening it still tries the embed, then the full site.
- No like counts: they go stale.

## 5. Chat features

What people expect from iMessage, WhatsApp and Signal. Tier 1 is complete before any public
build.

**Tier 1.**

| Feature | Plain's rule | Reference |
|---|---|---|
| Sending, sent, delivered, read, failed | States under the last message. A failed message shows "Not Delivered" and Retry; the outbox retries by itself. Read receipts on by default, one switch in the Passport turns them off both ways. | WhatsApp, Signal |
| Typing indicator | Follows the read-receipts switch. | all three |
| Drafts | Kept per conversation, on the device. | all three |
| Reply | Swipe right on a bubble, or long press. The quote sits above the new bubble; a tap jumps to the original, or says "Original message not available". | all three |
| Reactions | Any emoji, six quick ones in the bar. | iOS 18 tapbacks |
| Edit | 15 minutes, 5 edits, "Edited" shown, history on tap. | iMessage ([Apple](https://support.apple.com/guide/messages/ichtd68328c6/mac)) |
| Unsend | Up to 24 hours. Best effort: it removes the message on devices that receive the unsend, and says so. | Signal ([Signal](https://support.signal.org/hc/en-us/articles/360050426432-Delete-for-everyone)) |
| Photos and videos | System photo picker (no library permission). Compressed by default. Progress and Cancel while sending. | all three |
| Link cards | Section 6. | all three |
| Groups | Name, photo, members, admins, up to 32 members. Being added by someone you have not accepted lands in Requests. | |
| Mentions | `@handle`, a jump to the next mention. | |
| Mute | 1 hour, 8 hours, 1 week, always. A muted DM is silent; a muted group still notifies for mentions and replies to you (owner, 2026-12-04), and the menu says so. | WhatsApp, iMessage |
| Search | On the device, SQLite FTS5. | all three |
| Unread, mark unread | Decision 4. | |
| Pin conversations | Up to 9. | iMessage |
| Message requests | A first message or group add from someone you have not accepted waits in Requests: Accept, Block, Delete. Text only, one message until accepted. | WhatsApp, Signal |
| Block and report | Section 10. | WhatsApp, Signal |
| Notifications | Communication notifications with the sender's avatar, inline reply. At most two rows per conversation (messages; mentions and replies to you), updated in place; the first of a burst sounds, the rest update quietly. Full design: `docs/research/messages-notifications.md`. | |

**Tier 2, soon after.** Voice notes, disappearing messages, forwarding (labelled), polls, GIFs,
a second device (iPad, Mac, a new phone) with history moved from the old one, location, group
invite links.

**Tier 3, later.** Send later, watch together (SharePlay), translating a message (on-device
Translation framework), voice and video calls.

**Left out on purpose:** stories, channels, bots, public profiles, a browsable people directory,
contact upload.

## 6. Social platforms

### How a card is built

On the sender's phone, as Signal, WhatsApp and iMessage do
([Signal](https://signal.org/blog/i-link-therefore-i-am/),
[Mysk](https://mysk.blog/2020/10/25/link-previews/)). It leaks nothing to a server, works under
end-to-end encryption, and is one fetch at the user's request. (A server-side unfurl, as Discord
does, would see every shared link and is rejected for that.)

1. **Shared from a Plain tab** (not a private tab): read the page's Open Graph tags from the live
   page (`callAsyncJavaScript`, main frame, an isolated content world, meta tags only, as
   `FaviconService` does). The values are untrusted text like any other.
2. **Pasted, shared from another app, or from a private tab:** one fetch on an ephemeral
   `URLSession` (no cookies, no cache), with Signal-iOS's limits, which lasted
   ([LinkPreviewFetcher](https://github.com/signalapp/Signal-iOS/blob/main/SignalUI/LinkPreview/LinkPreviewFetcher.swift)),
   plus these: HTTPS only; at most 5 redirects, each re-checked; IP-literal, single-label,
   `.local` and other private hosts refused; 8 s total; 2 MiB read, `<head>` parsed only;
   images decoded only through ImageIO thumbnails at the card's size (1080 px; never above the
   2400 px cap), after checking the
   declared size, then re-encoded; text stripped of controls and bidi overrides and cut to
   length.
3. **Per platform:** keyless oEmbed where it gives metadata (YouTube, Vimeo, Spotify,
   SoundCloud, Bluesky, X, Reddit), Open Graph where oEmbed is empty (Instagram, Threads).
   Platform recognizers and parsers are pure code in `BrowserCore`; fetching is in the Messages
   engine.
4. The image is encrypted and uploaded like any attachment. Never the CDN link: Instagram's
   image links expire in about five days and video links in about two (checked 2026-12-04:
   `oe=6B18CEC2` is 2026-12-09). Cards hold no remote URL except the post's own address, and
   the recipient fetches nothing to show them.
5. The message can go before its card is ready; the card follows as an edit of the same message.
6. The text first, then the picture. The card is ready when its text is read (one fetch); the
   picture is a second fetch from another host (the platform's CDN) and follows. The platforms'
   preview pictures are already small (Instagram's Open Graph image is 640 px and 30 to 50 KB,
   YouTube's oEmbed thumbnail 480 px; measured 2026-12-05): over LTE the wait is the second
   connection, not the bytes (the Duo, 2026-12-05: 27 of 31 whole cards under 1.5 s, the
   slowest picture 6.6 s; 30 of 31 texts under 1.5 s). A picture that fails or is late leaves
   the text card standing.

### What each platform allows

Tested 2026-12-04 in WebKit (an offscreen `WKWebView`, iPhone user agent, each embed inside a
host page with an https base URL, as Plain will load it). Tier **A**: native card and official
embed, near-app feel. **B**: card, then the full site in the tab. **C**: card only; opening goes
to the full site or the platform's app.

| Platform | Tier | Card data | Opened post (what the test saw) |
|---|---|---|---|
| Instagram | A | Open Graph: caption, author, image. No video, duration or carousel fields | `/embed/captioned/`: a reel played inline from the embed's own play button, `MEASURE` height arrived, first paint about 0.4 s, no wall. The full site shows a full-screen "Open Instagram" modal |
| TikTok | A | Thin: oEmbed returns only the iframe and the page has no Open Graph. Author from the address. A poster image only if the legal read allows a snapshot of the player | `player/v1` in a host page played after a real tap; postMessage API for state and time. Loaded directly it answered TOO_MANY_REQUESTS and an app upsell |
| YouTube and Shorts | A | Keyless oEmbed | IFrame player in a host page with Plain's Referer and `playsinline`; Shorts play vertical. Loaded directly: error 153 |
| X | A | Keyless oEmbed (text, author) | `widgets.js` rendered in about 1.2 s, resize message. Video posts untested |
| Threads | A | Open Graph | Embed renders logged out. Its profile page deep-links to `barcelona://` by itself |
| Bluesky, Vimeo, Tumblr, Pinterest, Telegram | A | Keyless oEmbed or Open Graph | Official embeds render; Vimeo played inline after a tap |
| Spotify, Apple Music, SoundCloud | A | Keyless oEmbed | Embeds render; logged-out playback is previews (unverified); SoundCloud tries `window.open` |
| Reddit | A | oEmbed (answered a Safari user agent) | `embed.reddit.com` renders the post; comments need the full site |
| Mastodon | A (unverified) | Per-instance `/api/oembed` | Per-instance `/embed` |
| Apple Maps, App Store | A, native | Parsed address; iTunes Lookup API | MapKit; `SKStoreProductViewController` |
| Twitch, Kick, Substack, Medium, Google Maps, Snapchat | B | Open Graph | Full site in the tab. Twitch's player needs at least 400×300, wider than a phone |
| Facebook | C, to recheck | Open Graph | Meta's 2026-06-15 post says oEmbed is tokenless for Facebook too; the live test got 400. Proof item |
| LinkedIn, Discord invites, WhatsApp channels | C | Open Graph where present | No public embed for a shared link |

Rules for the post frame, from the test:

- **A host page, always.** Plain loads a small local HTML page with base URL `https://plainbrowser.com/`
  that iframes the embed, from a fixed template per platform with every value escaped. YouTube
  needs the Referer, Twitch `parent=`, and TikTok refuses direct loads. The host page itself
  makes no request.
- **Its own web view configuration**, owned by the pool: a non-persistent data store (no
  cookies, so every embed is seen logged out and no platform learns who opened it), no content
  rule lists, no page scripts (appearance, Hidden Items, cookie banners), camera, microphone and
  location denied, inline media on (`allowsInlineMediaPlayback`, or iOS plays video full
  screen). Going to the full site swaps in a normal tab web view with the user's ordinary
  protections.
- **Real taps only.** TikTok ignored scripted play; a scripted click stalled YouTube's frame for
  7 s. Plain never presses play; YouTube may use its IFrame API. WebKit itself holds an embed's
  media until a touch in it (`mediaTypesRequiringUserActionForPlayback = .all`) for Instagram;
  not for TikTok, whose player starts the sound a moment after the tap's event (it waits for
  the video's data), which WebKit then refuses: on the Duo the video ran without sound
  (2026-12-05; to be confirmed by the TikTok variants run). TikTok's player starts nothing by
  itself, Plain never passes `autoplay`, and the proof fails a link that plays untapped.
- **Messages are untrusted.** The host page accepts postMessage only from the platform's embed
  origin and only the known shapes (Instagram `MEASURE`, X `resize`, Threads a number, Bluesky
  `{height}`), clamps heights to 200 to 4000 pt, and passes them to Swift through one message
  handler in its own content world. Anything else is dropped. A fixed aspect ratio applies when
  no height arrives.
- **Every exit is caught.** Navigations without a user tap are refused. Custom schemes
  (`barcelona://`, `instagram://`) are refused. `window.open` and tapped links out of the embed,
  including https links an app might claim, load the full site in the same tab.

### What is not possible

- Native playback of Instagram or TikTok video. Instagram's file links exist only in the
  embed's private JSON; TikTok's answer 403. Extracting them breaks Meta's terms and breaks
  within days.
- Hiding parts of an embed (Instagram's header, "View more on Instagram").
- Stories, private posts, age-restricted posts and posts whose owners turned embeds off. These
  get the fallback card and the full site.
- Scrolling an Instagram feed or profile logged out without walls.

## 7. Account: the Plain Passport

Arc's sign-up ended with a personalised membership card that people shared as a badge of
belonging ([Inverse](https://www.inverse.com/input/design/the-browser-company-arc-design-interview));
it was also criticised for forcing an account
([Deceptive Patterns](https://www.deceptive.design/articles/arc-browsers-pushy-account-requirements)).
Plain keeps the card and drops the force.

1. First tap on Messages: one paper screen. "Continue with Apple", and "Use a Passkey" under it.
   No email, phone, password or birthday.
2. Pick a handle. Live availability check; a suggestion from the Apple name when Apple shares
   it. Lowercase letters, digits, `.` and `_`, 3 to 20 characters; domain-like and Plain-like
   handles reserved.
3. The Passport is printed: the card slides up, the handle types itself in, a light stamp with
   one `tap` haptic. Once.
4. **Front:** the Plain mark, `@handle`, "Member since December 2026", a member number
   ("No. 004213"), a sheen that follows the phone's tilt. **Back:** a QR code that adds you.
   Tap flips it.
5. **The code and link** are `https://plainbrowser.com/@handle`. Universal links cannot carry it: Apple
   ignores them for apps with the default-browser entitlement
   ([Apple](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser)),
   and Plain Dev lacks that entitlement, so only TestFlight shows the real behaviour. So: Plain
   recognises its own domain when it loads one (as the default browser, every tapped link loads
   in Plain); the system camera opens the link in the default browser; elsewhere a small web page
   shows the handle with an "Open in Plain" button (`plainbrowser://add/<handle>`) and the App
   Store link. `webcredentials:` for passkeys is a separate service and is not affected.
6. The Passport lives behind your avatar in Messages and, since 2026-12-09 (owner), behind Settings' first row too (one Passport, two ways in; docs/decisions.md, "Settings, simplified"): the card, Scan a Code,
   Share My Link, read receipts, Blocked, Devices, Sign Out, Delete Account.
7. Age: where state law requires it, the Declared Age Range API, never a birthday field
   ([Apple](https://developer.apple.com/news/?id=8jzbigf4)).
8. Reduce Motion: the print and stamp become a crossfade; the tilt sheen is off.

**Finding friends** without phone numbers: the Passport code in person, the link in any app,
exact handle search (no directory, no partial matches), and "people in your groups". No contact
upload.

**Losing a phone.** Three separate things, each with its own answer:

- **Signing in** again: the passkey syncs through iCloud Keychain; Sign in with Apple can be
  linked as a second way in after re-authenticating.
- **Being the same person to friends:** the account key (section 8) is a synced iCloud Keychain
  item, so a new iPhone on the same Apple Account adds itself as a new device under the same
  identity, and the user removes the lost phone in Passport, Devices (a new device list without
  it). Friends see "Abe added a new device" and "Abe removed a device". If the iCloud Keychain is
  gone too, or the account key may be stolen, the account key is replaced: every old device is
  revoked and friends see "Abe's identity changed" and must accept before their phones send to
  it.
- **History:** messages live on the device, stored decrypted in its protected database. A
  restore from an iPhone backup brings the history back without any key (device keys are
  this-device-only, so the restored phone registers as a new device);
  without a backup, history before the new phone is gone, and the app says so before Sign Out
  and Delete Account. Moving history between devices directly is tier 2.

## 8. Architecture

### Why there is a server at all

Owner's question, 2026-12-04: could Messages be peer to peer, with no server? Each device already
keeps the only full copy of its chats; the server is a mailman that holds sealed envelopes until
they are delivered. It cannot go further, for four reasons:

- **Push needs a trusted sender.** Sending a notification takes Plain's APNs key. Shipped inside the
  app, anyone could extract it and push to every user.
- **A sleeping phone accepts no connection.** iOS gives apps no background listener. Phone to phone
  works only while both apps are open, so a message to a locked phone must wait somewhere.
- **Finding someone needs a directory:** from `@handle` to that person's devices and keys.
- **Phones cannot reach each other directly** across carrier networks without relay servers
  (STUN and TURN), which are servers anyway.

A Bluetooth or Wi-Fi mesh (as in bitchat) works only nearby. CloudKit shared records remove our
server but deliver changes only as silent pushes, which iOS throttles, so notifications come late
or not at all; every friend needs iCloud, Android has no path, and Apple holds the keys unless the
user turned on Advanced Data Protection. Rejected.

### Server (Go on Railway)

| Piece | Choice | Why |
|---|---|---|
| Language | Go, standard library only, plus `pgx` (MIT) | `net/http` serves HTTP/2 and talks HTTP/2 to APNs; `crypto/ecdsa`, `crypto/ed25519`, `crypto/sha256`, `crypto/hmac` cover Apple tokens, passkeys, push tokens and bucket signing; `encoding/json` the wire |
| Process | One Go binary, one service | 100k users need about 30k open streams at peak; one machine holds that |
| Database | Railway Postgres with point-in-time recovery ([docs](https://docs.railway.com/volumes/point-in-time-recovery)): users, handles, member numbers, identities, account keys and signed device lists, prekeys, sessions (hashed random tokens with expiry), conversations, members, delivery queues, push tokens, blocks, reports, requests | Durable, restorable to any point in about four weeks, nothing to run |
| Live connection | An event stream over HTTP/2 (`text/event-stream`), with a resume cursor; sends are ordinary POSTs on the same connection | No WebSocket library on either side: `URLSession` reads the stream as bytes, Go's `http.Flusher` writes it. Railway never buffers event streams ([docs](https://docs.railway.com/networking/cdn#streaming-and-websockets)) but ends any request after 15 minutes ([limits](https://docs.railway.com/networking/public-networking/specs-and-limits#technical-specifications)), and after 5 minutes with no data, so the server writes a heartbeat comment every 25 s and closes each stream at 14 minutes; the app reconnects at once from its cursor, and after errors with jittered backoff (0.5, 1, 2, 5, 15, 30 s, ±20 %). A stream more than 256 events behind is closed and the app resyncs from its queue |
| Attachments | A Railway storage bucket, S3 API, presigned URLs (SigV4 by hand with `crypto/hmac`) | $0.015 per GB-month, operations and egress free ([billing](https://docs.railway.com/storage-buckets/billing)) |
| Push | APNs straight from Go: one HTTP/2 connection, .p8 token auth | The standard library speaks HTTP/2; no relay |
| Environments | A `dev` project (service, Postgres, bucket, APNs sandbox) for Plain Dev's bundle id; `prod` for TestFlight and the App Store. Nothing shared | Tests never touch real accounts |
| Code | `server/` in this repo, AGPL | |

**Thread safety.** Correctness lives in Postgres transactions, never in memory: sequence numbers,
deduplication, queues and notification jobs are rows. In memory there is only routing: a registry
of open streams, each stream owned by one goroutine that reads from its own channel. Every test
runs with `-race`; `go vet` runs in CI. Wake-ups go through Postgres `LISTEN/NOTIFY` from the first
deploy, so a send handled by one process wakes a stream held by another during Railway's deploy
overlap ([teardown](https://docs.railway.com/deployments/deployment-teardown)), and a second
replica later needs nothing new. Each open stream also re-reads its queue every 30 s, so a lost
notify delays a message, never loses it.

**Sending, exactly once.** The client message id is a UUIDv7, so it carries its creation time.
The sender's device sends one bundle: that id, a hash of the bundle, and one sealed envelope per
recipient device, including a copy for each of its own devices (the sending device too, flagged
"sent by you", so an app learns of what its Share extension sent). In one transaction the server:
refuses ids older than 30 days and ids reused with a different hash; inserts `(sender account,
sender device, client id)` under a unique key kept 37 days; takes the next conversation `seq`
(`UPDATE conversations SET last_seq = last_seq + 1 RETURNING last_seq`); inserts one queue row per
recipient device, each with that device's own increasing queue number; and inserts one
notification job per recipient device, open stream or not (the app shows nothing in the
foreground and clears as it reads). A repeat of the same bundle returns the first
answer. A retry after 30 days is refused as expired and the sender shows "Not Delivered".

**Limits.** At most 5 devices per account and 32 members per group, so a bundle holds at most 160
envelopes (about 37 on average for a full group at 1.2 devices each). An envelope is padded to one
of seven sizes up to 16 KB (text up to 4,000 characters, card data without its image), and a bundle
request is at most 4 MiB (`docs/messages-protocol.md` §8).

**Acknowledging.** Each device reads its own queue by its own queue number, across all its
conversations, and acknowledges up to a queue number only after the app has decrypted the
envelopes and committed them to its database, and has stored any photo or card image up to 2 MB.
Acknowledged rows are deleted, and unacknowledged ones after 30 days; a device that was away
longer sees "Some messages could not be delivered". Rows for revoked devices are dropped. Push is
a wake-up, never the data
([Matrix's lesson](https://2025.matrix.org/documents/talk_slides/LAB4%202024-09-21%2014_30%20Kegan%20Dougal%20-%20Unable%20to%20decrypt%20this%20message.pdf)).

**What gets a push.** The full design, its contract table and its accepted limits are
`docs/research/messages-notifications.md`. In short:

- Envelopes carry a class in the clear (`message`, `control`, `self`) and a per-recipient
  `notify` value (replacing the mention flag), which the sender signs. Typing is never queued.
  Blocked senders never push; a request pushes once, without its message (2026-12-07; it alerts since
  2026-12-28).
- Each conversation has at most two delivered rows, `m.<ref>` for messages and `p.<ref>` for
  mentions and replies to you, replaced in place; references are opaque per device.
- The server records the sound reservation before sending: the first message of a burst may
  sound, the rest update quietly, every retry is passive and silent. Busy groups get one job
  with a fixed deadline. A conversation open on another device (a 15-second visible signal)
  may hold an alert up to 3 seconds; otherwise alerts go at once.
- The server keeps per-device read positions (owner, 2026-12-04), computes the unread message
  count, and puts it in every alert's `badge`.
- Mute is server-visible per conversation, with its end time.

**Push.** Notification jobs are claimed by workers with `FOR UPDATE SKIP LOCKED`, so a crash
after the commit only delays an alert. A `message` alert carries `mutable-content` and the
envelope when it fits APNs's 4 KB, else a fetch hint. The Notification Service Extension shows
the decrypted text, or a passive "New message" with no sound when it cannot decrypt or verify.
Silent pushes are not used: iOS throttles them. Clearing a conversation read on another device,
and unsend, travel as filtered alert pushes only if Apple grants the notification-filtering
entitlement (owner: apply); without it, there are no clear pushes and rows clear when the app
next opens. The server keeps one HTTP/2 connection to APNs, reopens it when APNs closes it,
renews its provider token every 50 minutes and deletes tokens APNs reports invalid.

**Attachments.** Three steps, so every object is immutable, bounded and owned:

1. **Reserve.** A member asks to upload a given size and SHA-256 to a conversation. The server
   checks membership and the quota (1 GB and 200 uploads a day; photos up to 25 MB, videos up to
   100 MB in version 1), reserves the amount, and returns a presigned PUT to a random, single-use
   staging name, valid 5 minutes, with the content length and the SHA-256 checksum among the signed
   headers, so storage refuses any other body (to prove against Railway's buckets, section 14).
2. **Finalize.** The client calls `finalize`. The server checks the staged object's size and
   checksum, copies it to its final name (only the server ever writes final names), deletes the
   staging object, and records the attachment against the conversation. The encrypted message
   carries the attachment id, its decryption key and its SHA-256.
3. **Download.** A presigned GET, 5 minutes, issued only to members of that conversation.

A server job deletes unfinalized staging objects after an hour and final objects after 30 days
(Railway buckets have no lifecycle rules).

**Keeping attachments.** The app stores photos and card images up to 2 MB before it acknowledges
(above), so they never expire unseen while the app is used within 30 days. Larger photos and
videos download on arrival over Wi-Fi, otherwise on tap. Anything not downloaded within 30 days
shows "No longer available", for photos, cards and videos alike.

**Cost.** Railway list prices: $20 per vCPU-month, $10 per GB of memory, $0.015 per GB-month in
buckets with free operations and egress, service egress $0.05 per GB (unverified this session).
Hobby is $5 a month with $5 of usage included and buckets up to 1 TB; Pro, assumed $20 a month
with $20 included (unverified), is needed past 1 TB
([pricing](https://docs.railway.com/pricing/plans), [buckets](https://docs.railway.com/storage-buckets/billing)).
Assumptions: 20 messages a user a day, 2.6 envelopes per message on average (most conversations
are small), 1.2 devices per account, 3 attachments a day, 30-day retention, both environments.
Service and database figures are hypotheses until the load proof (section 14).

| Users | Plan | Service, Postgres, point-in-time archive | Egress | Bucket, photos only [0.3 MB] | Bucket, photos and 720p video [2 MB] | Total with video |
|---|---|---|---|---|---|---|
| 1k | Hobby | $5 (inside the plan) | under $1 | under $1 | about $3 | about $8 |
| 10k | Pro | about $20 to $30 | about $6 | about $4 | about $27 (1.8 TB) | about $55 to $65 |
| 100k | Pro | about $80 to $130 | about $60 | about $40 | about $270 | about $410 to $460 |

Video size is the variable that matters, so the app compresses video to 720p before upload. A
Hetzner machine would cut the service column roughly in half, at the cost of running it.

**Plan limits and the worst case (checked 2026-12-04 on docs.railway.com/pricing/plans).** Per
service: Hobby allows 6 replicas, 48 GB RAM, 48 vCPU and **5 GB of volume storage**; Pro allows
42 replicas, 1 TB RAM, 1,000 vCPU and up to 1 TB of volume. The binding Hobby limit is Postgres's
5 GB volume: queue rows wait up to 30 days for offline devices, so a backlog of about 1,000
devices offline for a month at 62 rows a day of about 2 KB is already about 3.7 GB. A full
volume stops Postgres, which stops Messages. **Decision (lead, 2026-12-04, owner asked to plan for
the worst case):** Hobby for the private alpha (`max_accounts` caps accounts at 200, far inside
every limit; the invite gate is off since 2026-12-05); Pro before the first public build, when
the cap rises and growth is no longer controlled; earlier if any alert fires. Alerts, sent to the owner's phone by the service's
own checks: Postgres volume at 60 % (upgrade now) and 80 % (page), memory over 70 % of the
service's limit, the month's spend projection over the usage alert. The upgrade is a billing
change, with no migration and no downtime. The hard usage limit stops services when reached, so
it is set as a ceiling well above the expected bill (owner's choice: $20 on Hobby), and raised
with Pro; a spend alert at half the limit comes first so a limit is never the first warning.

### Encryption

A pairwise, per-device design, the shape iMessage used for a decade. Each message is sealed
separately to every recipient device. There are no group keys, so group membership needs no key
protocol: a sender seals to the devices of the members it knows.

- **Account key:** an Ed25519 key made on the first device and stored as a synced iCloud
  Keychain item. It is the identity friends verify (a safety number). It signs the device list.
  Replacing it is an identity change: shown in every shared conversation, accepted before anyone
  sends to it.
- **Device list:** signed by the account key, with a version that only grows. Clients pin each
  contact's account key, keep the highest list version they have seen and refuse lower ones.
  Removing a lost device is a new list without it.
- **Device keys:** an Ed25519 signing key per device, listed in the device list, and an X25519
  prekey signed by that device key with the list version it belongs to; both this-device-only.
  Senders use a prekey at most 7 days old. The prekey rotates every 7 days; a retired private
  prekey is deleted as soon as the device's queue holds nothing sealed to it (usually within a
  day), and at the latest 30 days and 1 hour after its window ended (queue rows expire after 30
  days; `docs/messages-protocol.md` §7 rule 6).
  So a stolen device key opens recorded traffic sealed to the prekeys it still held, at most
  about six weeks and usually a week, and nothing after the device is revoked. There is no
  per-message healing; the app says so.
- **Message:** HPKE (RFC 9180, base mode, X25519, HKDF-SHA256, ChaChaPoly; CryptoKit since iOS
  17) to the recipient's prekey. HPKE base mode does not say who sent it, so the sender signs, with
  its device key, the canonical bytes of the whole context: protocol version, conversation id,
  membership version, sender account and device, recipient device and prekey id, client message
  id, sender timestamp, the `notify` value and reply target, and a hash of the body; the signed
  header, body and signature are then sealed together (sign, then seal, so a report can prove
  the plaintext; `docs/messages-protocol.md` §8). An unsend
  envelope also carries, sealed, the previous message, so a notification row can be rebuilt. The recipient verifies the signature against the
  sender's pinned device list; refuses a client id already recorded for that sender account and
  device (a record kept 61 days, even after the message is deleted); refuses timestamps more than
  10 minutes ahead or 61 days behind (30 days of accepted age plus 30 in the queue, plus a day;
  `docs/messages-protocol.md` §11).
- **Membership:** the creator is the first admin. Admins add and remove; anyone may leave. A
  change is a signed `control` envelope naming the previous membership version; the server orders
  changes by `seq`, and when two admins race, the first in `seq` wins and the other is refused and
  re-issued against the new version. Every send names the membership version it was sealed for;
  the server refuses a send for an old version, and the sender reseals for the current members.
  Recipients refuse a message from a sender who is not a member at that version. Removal stops
  routing at once; rejoining is a new add. A new member or device sees only messages sent after
  it joined. The server's list routes envelopes but cannot add a reader: clients seal only to
  members at the current version and to devices in their pinned device lists.
- **Not hand-built:** primitives, nonces, ratchets. Only CryptoKit primitives, composed per a
  written spec with test vectors, adversarially reviewed by Codex, then by an external
  reviewer before any public build.
- **Later:** MLS (RFC 9420) for larger groups and per-message healing; Apple's RCS encryption is
  moving the industry there
  ([GSMA](https://www.gsma.com/newsroom/press-release/ios-26-5-brings-e2ee-for-rcs-a-new-milestone-for-secure-cross%E2%80%91platform-messaging/)).
  The envelope's version field allows a second scheme; moving to it is real work, not a switch.
- Rejected: libsignal (its README says use outside Signal is unsupported), OpenMLS (no Swift
  binding, a dependency), sender keys (needs a membership and key-distribution protocol that
  pairwise sealing avoids at this group size).
- Limits written in the app: the server sees who talks to whom and when.

### The app

**One writer.** Only the app process writes `messages.sqlite`, advances state and acknowledges.
The extensions never write it:

- **Trust snapshot.** After every change, the app writes a small protected file to the App Group:
  conversations with their members and membership version, each contact's pinned account key and
  accepted device list, names, avatars and mute states, with its time. Extensions read it and fail
  closed: anything not in it is shown or sent as if unknown. Sign Out and Delete Account delete it
  with the keys.
- The Notification Service Extension decrypts for display only, verifies the sender against the
  snapshot, may lower urgency but never raise it, and writes nothing durable. With the filtering
  entitlement it may remove delivered rows and return empty content. Unknown or unverifiable: "New message". The app later
  fetches the same envelope from its queue and stores it.
- The Share extension first writes a handoff record (the conversation, the content and a fresh
  client message id) atomically to the App Group, then fetches the recipients' current device
  lists, verifies them against the snapshot's pinned account keys, seals and sends with that id.
  If it is killed or offline at any point, the app finds the record and sends it with the same id,
  so it goes once. The app imports the record into its own outbox and then deletes it; its own
  copy ("sent by you") is matched by the client id (`docs/messages-storage.md` S6.21).

This keeps the database single-process, as the planned SQLite layer assumes
(`docs/research/grdb-removal.md:79`), and leaves nothing for two processes to race on.

**Keychain.** One access group shared by the app and both extensions, and the app's own group for
the account key: synchronizable, readable only by the app and only while unlocked
(`docs/messages-protocol.md` §4). Device keys and the session token: this-device-only, after first unlock, so
the extension can read them while the phone is locked. One allowlisted file holds every Keychain
call (`scripts/lib/check-isolation.zsh` allowlists it), and the isolation scan is extended
to the extension folders. Plain Dev and Plain use different access groups, App Groups, server
environments and APNs topics.

**Files.** `messages.sqlite` (with its WAL and FTS index) and attachments live in the app's own
container, protected until first unlock, included in device backups, never in the App Group.

| Layer | New | Notes |
|---|---|---|
| `BrowserCore` | Message and card value types, platform recognizers and canonical ids (site chat's YouTube rules, `ig-viewer`'s Instagram patterns), Open Graph and oEmbed parsers, `MessagesRules` (edit and unsend windows, limits) in `FixedChoices` | Foundation only |
| `Storage` | `messages.sqlite`: messages, conversations, members, reactions, edits, drafts, the outbox, FTS5 | Raw SQL with explicit columns and `init(row:)`, on the SQLite layer of `docs/research/grdb-removal.md`; its contract for this file is agreed in phase 0 |
| New engine target `Messages` | `MessagesClient` (actor), `EventStream` (`URLSession` bytes), `Crypto` (CryptoKit), `CardBuilder`, `Session` (the Keychain file) | No UIKit. Seams for HTTP, the event stream, clock, randomness, Keychain and push, each with a scripted double |
| `FeatureUI` / `ShellUI` | Conversation list and conversation in UIKit (an inverted collection view, cells measured off the main thread in windows of about 200 messages, one batched diff per update, as Signal-iOS's `CVLoader`); Passport and info sheets in SwiftUI; the post frame and its zoom in `ShellUI` | Telegram-iOS (GPL-2.0) is studied for ideas only, never code |
| `WebEngine` | The embed configuration and the post-frame presentation of a tab (canonical address, host page, card data, return destination) | The pool owns every web view, as now |
| App extensions | `PlainShare`, `PlainNotifications` | Shared Keychain group; the App Group only for the trust snapshot and handoff records |

**Signposts.** Before implementation, the control table for Messages (in `docs/state-rules.md`,
like every other surface) lists every interaction, and each row names its signpost. It includes at
least: open Messages, open and leave a conversation, send, retry, react, reply, edit, unsend,
attach, cancel an upload, card build, open a post, back to the conversation, pin, mute, mark
unread, delete a conversation, search, accept, block or delete a request, report, block, create a
group, add and remove members, leave, open the Passport, sign in, scan a code, share the link,
add and remove a device, sign out, delete the account.

**Performance.** No work at launch; the unread summary waits for idle after the first frame. New
budgets in `perf/budgets.json`: `messagesOpenMs` (chip tap to the list drawn, target 150),
`conversationOpenMs` (row tap to bubbles drawn, 150), `sendMs` (send tap to the bubble on screen,
16, optimistic), `postOpenMs` (card tap to the frame drawn, 200; the card's image stands in until
the embed paints). Scroll hitches in a 1,000-message conversation use the existing hitch budgets.
The existing `memoryMB` counts only the app process (`perf/budgets.json:140`), so a new device
test plays two video embeds while ten tabs are open and checks that WebKit processes are
reclaimed and a crashed embed shows the card with "Tap to reload". Launch, link paint and memory
must not move.

**Motion.** Plain's motion table applies (`docs/ui-reference.md:290`). Each motion says where
something came from:

| Motion | What it says | How |
|---|---|---|
| Card to post tab, Back | "This is that post, bigger" | The tab switcher's card-to-tab zoom, interactive back; a fade when the card is gone |
| Conversation push, edge-swipe back | Depth | System navigation, the keyboard tied to the gesture |
| Send | "It left your hands" | The text morphs from the composer into its bubble, one short spring |
| Long press | "Acting on this message" | The bubble lifts over a blur, the reaction bar above |
| Keyboard | The composer and messages ride the keyboard | `UIKeyboardLayoutGuide`, `.interactiveWithAccessory` |
| Swipe to reply | A threshold | Rubber band; `threshold` haptic on crossing, `selection` on crossing back (`docs/ui-reference.md:295-307`) |
| Passport print | A moment, once | Slide, type, stamp |

All interruptible, none blocking input, crossfades under Reduce Motion. Dynamic Type, VoiceOver
and right-to-left layouts are checked in the matrix.

**Tests.** Pure rules and parsers in `swift test`. The protocol against published HPKE and HKDF
vectors and Plain's own vectors (which the Android client must also pass). Failure tests with the
scripted seams: retries, duplicate deliveries, a crash between commit and acknowledgement, a
dropped push, an expired envelope, a key change, a revoked device. UI tests with `-PlainTestMessages`
(scripted server, isolated Keychain group, no donated intents). Server tests in Go (`go test -race`) against a local Postgres; the same JSON fixtures as the app. The extensions on the device only.

## 9. Privacy

- No request on navigation, ever. The server learns nothing about browsing.
  Site Comments sends a site's name only on a tap, without the account
  (`docs/research/site-comments.md` §5).
- The sender's phone fetches a shared link once, to build its card. Recipients fetch nothing
  until they open the post, and then only the embed, with no cookies.
- Bodies, cards, attachments, reactions, edits, read receipts and typing are end-to-end
  encrypted. The server sees accounts, handles, who is in which conversation, when envelopes move
  and their size, each envelope's class (message, control, self) and mention flag, which
  attachments belong to which conversation, which conversations a user muted and until when,
  each device's read position per conversation (the latest only, with its time; deleted with
  the account), when a conversation is on screen on a device (a 15-second signal, not kept),
  and each envelope's `notify` value.
- **Reports are the exception the promise names:** a report sends the reported messages, shown to
  the reporter before they confirm, to Plain's moderation. They are kept 90 days, then deleted.
- **Unsend and Delete Account** remove what Plain controls. Unsend removes the message on every
  device that receives the unsend. Delete Account removes the account and its server data;
  messages already delivered stay on friends' phones ("Friends keep their copies."), because only
  a message signed by its sender may erase history, never the server's word
  (`docs/messages-protocol.md` §10; lead decision, 2026-12-04, the owner may revisit). Neither can
  remove screenshots or notifications already shown, and the app says so. An unsend is a `control`
  envelope with the same 30-day life as any other; a device away longer keeps the message.
- **Deleted stays deleted.** Delete Account removes the account's rows, queues and attachments at
  once, and adds its id to a deletion list kept 35 days, longer than the database's
  point-in-time window. A removed sign-in method and a ban are on that list too. After any
  restore, the server reapplies the list before it accepts traffic, signs every device out and
  drops undelivered envelopes (`docs/messages-operations.md` §7). Reports are kept 90 days; backups may hold a deleted report up to 4 weeks longer, and
  the privacy text says so.
- Clear History and Data does not touch messages.
- A privacy manifest (`PrivacyInfo.xcprivacy`) and new App Store privacy labels.

## 10. Safety and App Store

**Version 1 is a private alpha** on TestFlight for the owner and friends, and the server enforces
it through the account cap (`max_accounts`). Sign-up is open and Apple only (owner, 2026-12-05:
"why do we need passkey if we have the Apple login already, and what's the code I need to enter
afterwards?"): no invite code; Invite a Friend shares the `/get` link. A public build waits for
everything in this section.

- **1.2 user content:** filter, report, block, a published contact, timely answers, a demo
  account for review.
  - **Policy for text, under end-to-end encryption:** moderation is report-based, as WhatsApp and
    Signal do it. Plain does not scan messages, on the server or the phone. Reports, blocks,
    requests, limits and sanctions are the controls; the terms say what is not allowed.
  - **Images:** Apple's Sensitive Content Analysis framework blurs nude images on the device for
    users who turned it on in iOS, with Show and a way to get help.
  - **Report**, phase 1: from a message's menu; sends the chosen messages and up to 20 around
    them, shown first. The evidence is signed by the reporter's device and checked against the
    senders' signatures, so it cannot be forged. At most 10 reports a day per account.
  - **Block**, phase 1: stops delivery both ways at the server and hides the person everywhere.
  - **Limits**, phase 1, on the server: new accounts send at most 20 requests a day; 30 messages a
    minute per account; group adds by strangers become requests.
  - **Sanctions and review**, phase 1 for the alpha, by hand: each report sends a "New report"
    push to the owner's own Plain, the owner reads it with a command on the server (no email: it
    would carry message text off the server) and acts within 24 hours. The account ban (handle
    reserved) is in phase 1, so a person can be removed from the first report. Phase 2: warning,
    7-day send ban and a private review page on the server (lead decision, 2026-12-04, the owner
    may revisit; `docs/messages-moderation.md` §6, §7).
- **1.1.6 and 1.2 reject anonymous and random chat:** accounts are signed in, there is no
  directory and no random matching.
- **5.1.1(v):** Delete Account in the app. It revokes the Apple token (`/auth/revoke`, client
  secret signed with the .p8 key; the refresh token is stored at first sign-in, since the code
  expires in minutes).
- **4.5.3:** no promotional pushes, ever.
- **5.2.2:** cards show third-party content with attribution (platform mark, author) and link to
  the source. The lawyer's read covers Open Graph extraction, re-encoding and sending a preview
  image under encryption, and any player snapshot, before platforms beyond Instagram and YouTube
  are switched on.
- Age rating rises with user-to-user messaging; answer the questionnaire honestly.
- Law (lawyer first): US NCMEC reporting for apparent child abuse material once known; EU Digital
  Services Act contact point and terms; UK Online Safety Act risk assessment.

## 11. Site chat

Owner, 2026-12-04: Messages is the evolution of site chat, which may never ship. Nothing here
depends on it. Its branch stays as it is. Two of its pieces are Plain's own code and may be copied
with a review: the YouTube canonical ids in `FixedChoices`, and the decision notes on Sign in with
Apple and passkeys. Its TypeScript server is not reused.

## 12. Phases

Each phase goes through `docs/workflow.md`: implement in a worktree, verify on the device, Codex
code and design reviews, the perf gate, `matrix.sh --quick`; the full matrix before each
TestFlight build.

**Phase 0: decisions, specs, proofs.** Domain, the Railway `dev` and `prod` projects, Apple
capabilities (Sign in with Apple, associated domains, push, communication notifications, Keychain
group) on both bundle ids, and the request for the notification-filtering entitlement. No user-visible change. **Phase 0 ends when all of these hold:**

1. Section 3's decisions 1 to 4 and 7 are answered.
2. Every spec in section 13 is written and has had a Codex adversarial review with no blocking
   finding left. **Lead decision, 2026-12-04:** after 8 whole-set rounds, a focused redesign of
   own actions (4 rounds) and 4 more whole-set rounds (blocking 6, 4, 3, 2), every finding was
   fixed and the last ones were edge cases, not design faults; an adversarial reviewer finds new
   edges in specs this size every round. The specs are accepted for phase 1 with the last round's
   two fixes unreviewed. Phase 1's Codex code reviews check each spec section as it is built, and
   the external crypto review (before the first public build) covers protocol, wire and storage.
3. Every proof in section 14 has passed, or its failure has changed this plan.
4. This plan's open review findings (section 16) are closed by those specs and proofs.

The external crypto review and the lawyer's read are not phase 0; they gate the first public
build (phase 2).

**Phase 1: private alpha for the friend group.** Passport (Apple and passkey), handles, the code
and link, requests; one-to-one and groups; text, cards for Instagram and YouTube first, then every
tier A platform the legal read clears; the post frame; reply, reactions, edit, unsend, drafts,
delivery states, retry; mute; push with inline reply; the Share extension; group admins (add,
remove, leave); block, report with the owner's review by hand, the account ban, limits, open
sign-up with Continue with Apple (the invite gate off, 2026-12-05), Delete Account; the update
intro mechanism (`update-intro.md`) and its Messages instance for people who finished the intro
before Messages, built behind its ships flag (`messages-update-intro.md`).

**Phase 2: the rest of tier 1, then the first public TestFlight.** Photos and videos, mentions,
search, pins, mark unread, the moderation page and the rest of the sanctions, the external crypto review and the
lawyer's read closed, passkeys as a second way in (the engine's seam is ready).

**Phase 3: the feel.** Reels-style paging through a conversation's videos, voice notes,
disappearing messages, motion polish.

**Phase 4: more devices and Android groundwork.** A second device with history moved from the
old one; FCM on the server; the Android client against the frozen wire spec and test vectors.

## 13. Specs written before code

Each is a file in `docs/`, written and reviewed adversarially by Codex in phase 0.

1. **Protocol** (`messages-protocol.md`): keys and their storage classes; the canonical signed
   bytes; HPKE parameters and `info`; device lists (versions, pinning, rollback refusal, add,
   remove, lost device); account key replacement versus device revocation; prekey signing,
   rotation, the 7-day stale limit and deletion; membership versions (predecessor, ordering by
   `seq`, races, stale sends, removal, rejoin, new devices); replay records and timestamp skew;
   envelope classes, sizes and limits; the trust snapshot's contents and fail-closed rules; test
   vectors. External review before the first public build.
2. **Auth contract** (`messages-auth.md`): Apple token checks (issuer, audience for app and
   Services ID, expiry, nonce), WebAuthn checks (single-use challenges with a 5-minute life,
   origin, RP id hash, user presence and verification, `none` attestation, DER to raw signature
   conversion, a sign count of 0 accepted), linking a second sign-in method after
   re-authentication, sessions (random 32-byte tokens, stored hashed, 90-day sliding expiry,
   revoke on sign out and delete), and rate limits.
3. **Wire contract** (`messages-api.md`): every endpoint and event, version 1: bundles and their
   ids and hashes, per-device queue numbers and acknowledgement, the event stream (heartbeats,
   rollover, resume, backoff, slow consumers), attachments (reserve, finalize, download), push
   payloads, invites; with JSON fixtures shared by the Swift and Go tests and later Android.
4. **Storage contract**: what `messages.sqlite` needs from the SQLite layer (migrations, FTS5,
   batched writes off the main thread), agreed with the GRDB-replacement work before phase 1.
   If that work has not landed, Messages uses its step-1 API, which keeps the same shape.
5. **Moderation** (`messages-moderation.md`): the text policy, limits, report-flood limits,
   sanctions, the review page, response times, retention.
6. **Deletion and restore** (`messages-operations.md`): deletion lists, the restore procedure,
   backup and report retention, the job that deletes attachments, monitoring and alerts for the
   one service.

## 14. Proofs before code

Each has a pass condition. A failure changes the plan before anything is built.

| Proof | Pass |
|---|---|
| APNs, end to end | From the deployed `prod` service to a TestFlight build: delivered, token replacement and invalid-token cleanup handled |
| Event stream | On LTE and Wi-Fi through Railway's edge: first event under 300 ms after a send; an idle stream survives past 5 minutes on heartbeats; the 14-minute rollover, a network change, a deploy overlap and 5,000 streams reconnecting at once all end with nothing lost or doubled |
| Delivery under failure | The server killed after a commit and before its push, and APNs closing the connection: exactly one queue row and one notification job per eligible recipient device, at most one sound per reservation, and every alert APNs delivers arrives once (`docs/messages-api.md` §17) |
| Bucket uploads | Railway's bucket refuses a presigned PUT whose length or SHA-256 differs from the signed ones, and a reused staging URL cannot overwrite a final object |
| Instagram on the Duo | A corpus of 30 real shared links (posts, reels, carousels, deleted, private, age-restricted, from two regions over VPN-free networks): the embed plays inline after one tap with no wall, or the fallback card and full site apply. Passed on macOS WebKit for one reel and one photo |
| TikTok on the Duo | Plays inline, with sound, after a real tap in the host page. Passed on macOS WebKit; on the Duo it played without sound (2026-12-05), fix awaiting its device run |
| YouTube's own page on the Duo | The real `m.youtube.com` watch page in a normal tab (owner, 2026-12-05: no post frame, no embed) plays inline with no wall or app prompt, signed out. The same run looks at TikTok's own page as a candidate |
| Facebook oEmbed | Tokenless call succeeds or the row stays tier C |
| Card-to-tab zoom | The switcher's zoom from a conversation cell into a new child tab, and back, lands right with a recycled cell, a deleted message, a tab switch in between and after a relaunch |
| Passkeys | Registration and sign-in on Plain Dev against the `dev` service with `webcredentials:`; then on TestFlight |
| Passport link on TestFlight | The code opens in Plain from the camera, from Messages and from another browser |
| Notifications | Proofs P1 to P13 of `docs/research/messages-notifications.md`: bursts, busy groups, mentions while muted, Focus, locked phone, read on another device with and without the filtering entitlement, badge from the payload |
| Notification Service Extension | Decrypts and shows a communication notification with the avatar while the phone is locked, within its time and memory; shows "New message" when it cannot |
| Sign-in inside the Share extension | Sign in with Apple and passkey requests present and complete inside `PlainShare`; until proven, the extension offers Save for Later |
| Share extension memory | Peak under 60 MB with 10 photos and 1 video, measured in Instruments on the device |
| Places row at every size | `matrix.sh --quick` on the rows the UX plan lists, signed in and out; Display Zoom on a mini by hand |
| Share extension | Builds an Instagram card and sends within 5 s on LTE, no web view; killed at each step (after the handoff record, mid-send, after the server committed), the message is sent exactly once |
| Backup restore | A phone restored from backup shows its full history and registers as a new device |
| Load | 30k idle streams and 150 sends a second (100k users' daily peak, 10 % of them to full 32-member groups, about 900 queue rows a second) on one Railway service: under 1 GB of memory, p99 send-to-wake under 100 ms, Postgres under half its capacity. These numbers replace the cost table's hypotheses |
| Embeds and memory | Two live embeds, one of them playing, and ten tabs on the Duo for 60 s: no jetsam of the app; a killed embed recovers. Two never play at once: WebKit pauses the first embed when the second starts (measured, `docs/research/messages-proofs.md`), which is what paging needs (§4: the embed on screen and the next) |
| Card build | Instagram, YouTube, X cards ready under 1.5 s on the Duo over LTE. Ready is the card with its text (platform, author, caption); the picture fades in when it lands and its time is reported apart |
| Update intro | The device proofs of `docs/research/messages-update-intro.md` §8: an update over a real install, never twice, a pre-update backup, a fold mid-slice |

## 15. Risks

1. **Platforms change their embeds or start walling them.** Official embeds are the most stable
   thing they offer; the fallback card and full site always work. The `MEASURE` message is
   undocumented; a fixed aspect ratio is the fallback.
2. **Composed encryption.** CryptoKit primitives only, a written spec, vectors, two reviews,
   honest limits.
3. **One service.** A crash or deploy drops every stream for seconds; the apps reconnect from
   their cursors and nothing is lost, since queues are in Postgres. A second replica is the
   next step when needed.
4. **App Review** on chat inside a browser. No rule forbids it; tier 1 safety is complete before
   any public build.
5. **One person runs moderation and the server.** Private alpha first; requests, limits and no
   directory keep strangers out; the 24-hour response is a real weekly cost once public.
6. **Video storage cost.** On-device compression and the 30-day server life hold it.

## 16. How this plan was checked

- Seven research passes with sources, two hands-on: live requests against every platform and a
  WebKit test of the embeds (2026-12-04).
- **Codex adversarial review, round 1 (2026-12-04):** 34 blocking and 5 polish findings. All were
  taken. Main changes in revision 2: pairwise per-device encryption instead of sender keys, with
  a synced account key, prekey rotation and the honest forward-secrecy limit (findings 2 to 5,
  7); specs written before code (6, 32); a single writer process, extensions that never write the
  database, explicit Keychain classes and environments (8 to 10); a summary fetch beside push and
  a full push and relay proof (11, 12); exactly-once sending and acknowledgement rules (13, 14);
  attachment retention, authorization, quotas and costs (15 to 17); honest deletion and report
  wording (18, 19); a moderation model and a private alpha (20); no preloading and a dedicated
  embed configuration (21, 22); an embed memory test (23); Plain's own zoom and the child-tab
  Back rule (24, 25); the frame's address, origin and trust model (26, 27); card-fetch defenses
  and optional fields (28, 29); the legal read scoped to card data (30); test seams (31); site
  chat ownership (33); groups in phase 1 (34); drafts and failure states, share-sheet wording,
  signposts and haptics, the Facebook row (35 to 38).
- **Notifications:** `docs/research/messages-notifications.md`, reviewed by Codex in two rounds
  (20, then 8 blocking findings). Round 2's findings were removed by simplifying (a stateless
  extension, the server's badge, no clear pushes without the entitlement); the remaining edge
  cases are written down as accepted limits. No third round.
- **UX plan:** `docs/research/messages-placement.md`, reviewed by Codex in two rounds (16, then 7
  blocking findings, all fixed; no third round). Its open items are proofs in section 14.
- **Owner decisions during revision 2:** no TypeScript server (Go chosen); site chat no longer
  constrains this plan.
- **Codex adversarial review, round 2 (2026-12-04):** 16 blocking and 2 polish findings. All taken
  in revision 3: prekeys kept until nothing sealed to them is pending (1); versioned, pinned device
  lists, lost-device removal and account-key replacement (2); ordered membership versions, stale
  sends refused and resealed, an admin model in phase 1 (3); signatures over the whole context,
  lasting replay records, timestamp skew (4); UUIDv7 ids, reuse refused, per-device queue numbers
  (5); transactional notification jobs, `LISTEN/NOTIFY` from day one, queue polling (6);
  heartbeats under Railway's 5-minute idle limit, backoff, slow consumers (7); the Share
  extension's handoff record and self-copies (8); the trust snapshot for extensions (9);
  decrypted storage before acknowledgement, expiry states for every attachment (10); reserve,
  finalize and download for attachments (11); device, group and envelope limits and a group load
  test (12); the cost table recomputed with plans, and the headline fixed (13); envelope classes,
  server-visible mute and the mention flag (14); deletion lists and the restore procedure (15); the
  invite gate and phase-1 safety (16); phase 0's exit conditions (17); the signpost inventory (18).
- **Status:** the plan's text answers every finding of both rounds. What remains open is detail
  that belongs in the specs of section 13 and the results of section 14; phase 0 does not end until
  both exist and pass review. No third review round was run on this revision.
