# Messages phase 0: the proofs that need no account (2026-12-04)

Harnesses for the proofs of `messages.md` §14 that need no account, server or domain. They are
Debug-only: every line is under `#if DEBUG`, so Release (TestFlight, the perf gate,
`install-duo.sh`) has none of it. The only Release change is behavior-neutral: the switcher's zoom
(`TabGalleryTransition`) now reads the gallery through the `CardZoomSource` protocol so a
conversation can use the same zoom (gallery A/B below).

| §14 proof | Harness | Pass |
|---|---|---|
| Instagram on the Duo | Embeds | Each of 30 links: plays inline after one tap with no wall, or the fallback applies |
| TikTok on the Duo | Embeds | Inline, with sound, after a real tap |
| YouTube's own page on the Duo | Own pages | The `m.youtube.com` page in a normal tab plays inline, no wall or app prompt |
| Facebook oEmbed | Card build (last row) | Tokenless call succeeds, or the row stays tier C |
| Card build | Card build | Instagram, YouTube, X cards' text ready under 1.5 s on the Duo over LTE; the picture's time apart |
| Card-to-tab zoom | Card to tab | Lands right with a recycled cell, a deleted message, a tab switch in between, after relaunch |
| Embeds and memory | Embeds and memory | Two live embeds, one playing, and ten tabs for 60 s: no jetsam; a killed embed recovers |

## Run them on the Duo, unattended (lead)

One command, with the Duo unlocked, on Wi-Fi, and nobody using it:

```
scripts/proofs-duo.sh run-all ["note"]
```

- It stops at once (exit 2, with the reason) when the Duo is locked, unreachable or busy
  (another `run-all`, or any xcodebuild or devicectl on it).
- It builds and installs the Debug Plain Dev, runs the Proofs test plan (`PlainProofUITests`:
  embeds, own pages, the TikTok variants, card build, embeds and memory, six zoom cases;
  `PROOFS_ONLY=testOwnPages,testTikTokVariants` runs only those), pulls the results and screenshots to
  `build/proofs-duo/<time>/`, writes `summary.md` there, and reinstalls the Release Plain Dev with
  `scripts/install-duo.sh --no-launch`, also on failure or Ctrl-C. XCUITest's runner app is
  removed again. Plain keeps the screen awake while the proofs run; no device setting changes.
- `summary.md`: §14's conditions with PASS, FAIL, LOOK or not run, then one row per embed link
  (verdict, first frame, tap to playing, network, screenshot), each card build, each zoom case and
  the memory run. LOOK is a video that loaded but did not play: only its screenshot tells a wall
  drawn inside the frame from a player that did not start. LTE and a second region are always
  "not run": an unattended run never changes the network and cannot move the phone.
- About 30 minutes (embeds about 15, memory about 5).

The drivers tap like a person (XCUITest's taps are touch events for WebKit) and take the screen's
own verdict (`verdict.auto`, `autoVerdict()` in `EmbedProofViewController`). Nothing runs in an
embed. Every tap on an embed lands inside the part of it that shows (the screen reports where:
`stage=` in its state), on the player's play button when WebKit exposes one there. Playing means
WebKit says the media is not paused and the page makes sound (`ProofPlayback`): the public state
alone reads `playing` for a video that never started. A reel Instagram replaces with its own notice
(no player; a tap only opens the post on Instagram) stays unclassified on the screen, which
records the signs of it; the summary counts it as shown once that run's screenshot has been read
and the link's address is written to the run's own `read-notices.txt` (one a line, then
`scripts/lib/proofs-report.zsh <out>` again); it is LOOK until then, and never carried to another
run. Every result carries the
harness version (`ProofContext.harness`): the summary never scores an older result by today's
rules. Screenshots are of the screen Plain is
on (the Duo's inner one when open), upright. Results go to `tmp/PlainProofResults/<run>` in the app's container, apart from the test
store, so each driver can reset the store without losing the earlier results.

## Run them on the Duo by hand (fallback)

The proofs need a Debug build. It installs as Plain Dev, so it replaces the Release Plain Dev
until `scripts/install-duo.sh` puts that back. Every launch is isolated (`-PlainTestStore`):
the proofs' tabs, history and website data never touch Plain Dev's own.

1. `scripts/proofs-duo.sh install` (Debug build, install; log `build/proofs-duo.log`).
2. Unlock the Duo, Auto-Lock off.
3. `scripts/proofs-duo.sh launch hub --reset` opens the list. Type a run note first (place and
   network, for example "Austin LTE"); it goes into every result. Three fingers held anywhere
   bring the list back. `launch <proof>` opens one directly: `embeds`, `cards`, `zoom`, `memory`.
4. Run each proof (below), once on Wi-Fi and once on LTE (Wi-Fi off). §14 also asks for a
   second region: the run note records where each run was.
5. `scripts/proofs-duo.sh pull` copies the results to `build/proofs-duo/` (JSON and CSV, one
   file per run, named by proof and time). `--reset` empties the store with the results: pull
   before a reset launch.
6. When done: `scripts/install-duo.sh` (Release Plain Dev back).

### Embeds

One corpus link at a time (34: 30 Instagram, 4 TikTok; X has no embed here, and YouTube opens
its own page: "Own pages" below) in
Plain's host page (`EmbedHostPage`, base URL `https://plainbrowser.com/`) inside the pool's embed
web view: its own non-persistent store, no content rules or page scripts, inline media, play only
after the user's own tap (held by WebKit itself for Instagram; not for TikTok, see "What the
Duo's runs of 2026-12-05 found"), at most two live. Nothing loads before its link shows.

- Tap play once, as a person would (Plain never presses play). Watch it.
- Tap the verdict: **Played** (inline after one tap, no wall), **Shown** (a photo or carousel
  rendered), **Wall** (a login or app wall), **Fallback** (the post did not show: deleted,
  private, age-gated, or embedding off). The screen moves to the next link.
- **Full site** opens the post in a normal tab (the post frame's "Open on <platform>"); three
  fingers bring the list back, and Embeds resumes at the same link.
- The screen records per link (`embeds-<run>.json`): host page and iframe load times, Instagram's
  `MEASURE` time and height, the first tap, tap to WebKit reporting media playing, whether it went
  full screen, player events (TikTok state, YouTube state and errors: 153 is the Referer error),
  every refused exit (top navigation, custom scheme, new window), the embed frame's own
  navigations (login walls show here), a process end, its suggested verdict and yours. For
  TikTok also its player's own word: playing (`tapToPlayerPlayingMs`), mute, volume and the
  video's clock. A player that says it plays while WebKit hears no sound is `played-silent`
  (a fail: a person hears nothing); one that plays before any tap is `autoplayed` (a fail). Load and
  `MEASURE` times stand in for first paint (WebKit reports no paint inside a cross-origin frame);
  your verdict is the visual check.

### Own pages

`scripts/proofs-duo.sh launch ownpages` (or "Own pages" in the list). Each YouTube link opens as
a card will open it (owner, 2026-12-05): its own mobile page in a normal tab, through the
normal tab path, with the user's protections and no post frame. A panel over the bottom of the
browser shows what the screen saw; the page above it is the real tab. Then the four TikTok
links the same way, as candidates: TikTok keeps the post frame until a device run shows its
page plays signed out with no wall or app prompt.

- Tap the page's player once (unless it already plays with sound), watch, then **Played**,
  **Wall** or **Auto**.
- The panel records per link (`ownpages-<run>.json`): the page's address once settled
  (`m.youtube.com`), every address it went through and the one that reads as a wall (a sign-in
  or consent page, another site, the App Store), load time, the first tap, tap to WebKit
  reporting media playing with sound, playing before any tap (a tab holds only sound for a
  touch; recorded, not a failure), full screen. Nothing runs in the page.
- Sound in the tab is all the screen can tell: an advertisement makes it too, and an app prompt
  may be drawn over the page. So the summary holds a `played` link at LOOK until its
  screenshot (`ownpage-<n>`) has been read and the link's address is written to the run's own
  `read-ownpages.txt` (one a line, then `scripts/lib/proofs-report.zsh <out>` again), as for
  Instagram's notices. Fewer than the corpus' links with a verdict is INCOMPLETE.

### TikTok variants

`testTikTokVariants` walks the four TikTok links twice with a listening probe: with WebKit
holding the media for a touch (`-PlainProofTikTokMedia tap`, what the Duo's first runs had) and
without (`free`, what the embeds now use). Results: `embedvariant-<rule>-<run>.json`; the summary's
"TikTok variants" table has each link's verdict, tap to sound, tap to the player's own
"playing", mute, volume, clock and player events, and the probe's lines.

The probe (`EmbedHostPage.probe`, only with `-PlainProofEmbedDiagnostics`, never part of a
pass) runs in every frame in a content world of its own and only listens: each media element's
events with its state (muted, volume, ready state, clock, decoded audio bytes, size), failed
loads, script errors, rejected promises, policy violations, the first touches, and every two
seconds a count of the frame's media elements and canvases. It calls nothing in the embed and
changes nothing.

### Card build

**Run** builds the corpus' 31 Instagram, YouTube and X cards one after another with
`CardBuilder` (`Messages` engine target): one ephemeral fetch each, HTTPS only, at most 5
redirects re-checked, local and IP hosts refused, 8 s cap, 2 MiB head read, the image decoded
through ImageIO only (at the card's size, 1080 px) and re-encoded. YouTube and X read keyless
oEmbed; Instagram reads Open Graph. A card is ready when its text is (platform, author,
caption): its row shows then, with the picture's place kept from the card's data (oEmbed's
thumbnail size, `og:image:width` and `height`, else Instagram's own shapes), and the picture
fades in when it lands. The pass is the text under 1.5 s (`textMs`); the picture's time
(`pictureMs`) is reported apart, and a picture that fails leaves the card standing
(`pictureFailure`). Each card shows as a conversation draws it, with its times. **Run 3×** repeats it. The last line asks Facebook's Graph `oembed_post` with no
token. Results: `cards-<run>-<time>.json`. Signposts `proof.cardBuild` and its three phases.

### Card to tab

A mock conversation (40 messages, 14 cards: posts, reels, a Short, a TikTok, an X post and an
unreadable one) over the browser. Tapping a card opens its post in a new tab that grows out of the
card with the switcher's own zoom (`TabGalleryTransition` through `CardZoomSource`, not a copy:
`Motion.galleryZoomSpring` from a tap, `Motion.galleryZoom` after a finger, interruptible, a
crossfade under Reduce Motion). The tab's typed opener (conversation id and message id) is kept in
`zoom-state.json`, so it survives relaunch. On the tab's first page, Back and the edge swipe zoom
the page back into its card: the conversation reopens at the message (scrolled to it when needed);
the swipe drives the zoom with the finger and commits by the opener swipe's own rule. When the card
is gone (deleted, or another conversation), the page fades instead. Signposts
`messages.openPost`, `messages.backToConversation` (and their first frames).

Check each case and that it lands right (the page settles exactly on the card, no jump, no flash):

1. Tap a card, Back. Again with the edge swipe, slowly, then let go short (the page returns).
2. Recycled cell: open a card, Back; scroll far up and down; open another, Back.
3. Tab switch in between: open a card, open the switcher, pick another tab, come back to the post
   tab, Back: it zooms into its card.
4. After relaunch: open a card, `scripts/proofs-duo.sh launch hub` (no reset), close the list,
   Back on the restored post tab.
5. Deleted: open a card, three fingers, Card to tab, long-press that card, Delete, Close, Back:
   the page fades.
6. Tap the moving page mid-zoom: it turns back.

### Embeds and memory

1. **Open 10 tabs** (ten big sites through the normal tab path, each shown so it loads).
2. **Start**: a YouTube video and an Instagram reel load. Tap play on the reel, then on the
   YouTube video: the reel pauses (WebKit lets one page at a time make sound, so two embeds
   never play at once; paging needs only the one on screen playing and the next one live).
   Leave it at least 60 s (the status line counts `live`: seconds with both embeds live and one
   playing).
3. **Kill A** ends embed A's web content process on purpose (WebKit's Debug-only
   `_killWebContentProcess`, and `_killWebContentProcessAndResetState` when WebKit has not told
   of the end 3 s later; the result's `kills` say which way worked): it shows "Tap to reload".
   Tap it, then play again. Same for B.
4. **Stop** writes `memory-<run>-<time>.json` (live seconds, both-playing seconds, taps, peak
   app footprint, least memory left, kills, reload times); the samples are in
   `memory-<run>-<time>.csv` (every second: app footprint, memory left, each embed playing, live
   tab web views, live embeds, taps, and WebKit's raw state and sound for each embed).
5. WebKit's own processes do not count in the app's footprint. From the Mac while it runs:
   `scripts/proofs-duo.sh processes` before Start, while both play, and after Stop (WebContent
   processes should be gone after Stop), or Instruments' Activity Monitor template on the device
   for their memory.
6. Jetsam: a run that never reached Stop leaves a marker; the list says "Last memory run ended
   abnormally" at the next launch and writes `memory-abnormal-<time>.json`.

Pass: no jetsam of the app, both embeds live with one playing for 60 s, nothing played before
its tap, each killed embed showed "Tap to reload" and played again, and WebContent processes went
after Stop.

## What the Duo's runs of 2026-12-05 found (msg-device-fixes lane)

Two runs on the Duo (iOS 27.3): Wi-Fi and LTE.

- **TikTok played, without sound.** Read as "black": three of the four screenshots were taken
  after a short video had ended; the fourth shows the video. TikTok's player reported ready,
  buffering, playing and (for the short ones) ended at the video's own length, and WebKit never
  heard sound, so the screen never called it playing. The player (read from its script,
  2026-12-05) starts the video once its data has loaded; when that is after the tap's own
  event, WebKit (holding all media for a touch) refuses the sound and the player goes on
  muted. It also has a second way to play, through WebCodecs, which a simulator does not take.
  Fix: TikTok's embed is no longer held for a touch (`EmbedHostPage.holdsMediaForTap`); its
  player starts nothing by itself, and a link that plays untapped fails. Not yet confirmed on
  the device: `PROOFS_ONLY=testTikTokVariants` shows both rules side by side with the player's
  mute and volume and the probe's lines.
- **Card pictures over LTE.** 27 of 31 whole cards under 1.5 s; the misses were the picture (up
  to 6.6 s), a second connection to the platform's CDN. The pictures are already small
  (Instagram 640 px, 30 to 50 KB). The card is now ready when its text is, and the picture
  fades in. By that rule the same LTE run has 30 of 31 under 1.5 s (median 270 ms); the miss
  is one page whose own fetch took 2.5 s.
- **A killed embed never showed "Tap to reload".** The embed went on playing with sound after
  the kill (the run's samples), so `_killWebContentProcess` did not end the process, or WebKit
  did not see it end; the delegate was never told. Plain's recovery was not at fault. The kill
  now falls back to `_killWebContentProcessAndResetState` and records each step with the
  process id.

Simulators after the fixes (iPhone 17 and the Duo's inner screen, iOS 27.2, the Mac's Wi-Fi);
they say the harness holds, not that §14 passed on the Duo:

| | iPhone 17 | Duo inner |
|---|---|---|
| Card build (text under 1.5 s) | 31/31, median 241 ms, max 831 ms; picture median 320 ms | 31/31, median 214 ms, max 392 ms; picture median 296 ms |
| TikTok embeds | 4/4 played with sound, one tap | 4/4 |
| TikTok variants (`tap` and `free`) | 8/8 played with sound | 8/8 |
| YouTube's own page | 4/4 played inline on `m.youtube.com` (one after a load with no tap) | 4/4 |
| TikTok's own page (candidate) | 3/4 played inline, an "Open app" button in its header, no wall; 1 did not start | the same |
| Embeds and memory | pass; both kills told by `_killWebContentProcess` in 52 ms | pass |

On the simulator both TikTok rules play with sound: the probe shows the player making its
video at the tap and calling play about half a second later, which the simulator's WebKit
allows. Only the Duo tells the two apart.

## Simulator results (msg-proofs lane, 2026-12-04)

iPhone 17 simulator, iOS 27.2, the Mac's Wi-Fi. Not the Duo and not LTE: these say the harnesses
work, not that §14 passed.

- **Card build:** 31 of 31 under 1.5 s (median 356 ms, max 624 ms; YouTube and X 104 to 415 ms
  through oEmbed, Instagram 249 to 624 ms through Open Graph, all 24 with their picture). X oEmbed has no
  picture: an X card is text only unless the page is read. **Facebook:** Graph `oembed_post`
  without a token answered 200 with the embed's HTML (also checked by curl from the Mac), and no
  author or picture: Facebook's embed is reachable without a token, and its card needs Open Graph.
- **Embeds** (one automated tap each, no verdicts): Instagram's `MEASURE` reached the bridge in
  its own content world for all 24 live posts (heights 504 to 1245 pt, about 2.9 s after the host
  page on the simulator); 7 of 8 reels reported media playing about 110 ms after the tap (the
  eighth shows Instagram's own label over the video); the 6 deleted, private and age-restricted
  links loaded Instagram's "may have been removed" page and sent no `MEASURE` (fallback). All 4
  YouTube links played about 135 ms after the tap, no error 153. TikTok's player rendered with its
  play button in the host page, but the automated tap did not start it and no player message
  came: **open on the Duo** (a real finger may differ from a synthesized touch).
- **Card to tab:** all four cases pass in the UI test (`MessagesProofTests.testCardToTabAndBack`:
  Back, edge swipe, after relaunch, deleted card fades); 30 fps strips read by the lane.
- **Switcher unchanged:** gallery A/B (Release, iPhone Duo simulator, 3 interleaved rounds,
  `messages` vs this branch): open 299.7 / 300.1 / 300.0 ms vs 300.0 / 300.1 / 300.1 ms; card to
  tab 303.0 / 304.1 / 303.7 ms vs 303.7 / 301.7 / 303.3 ms.

### Unattended run on the simulator (round 2)

The Proofs plan end to end on an iPhone 17 simulator (the `run-all` steps without the device):
all drivers passed, the mid-zoom tap skipped (XCUITest waited for the zoom to land).

- Embeds: 37 of 38 pass with no person: 10 posts and 6 carousels shown, 7 of 8 reels played
  (about 110 ms tap to playing), 6 dead links fell back, 4 TikTok and 4 YouTube played (108 to
  129 ms, no error 153). TikTok plays when the tap lands on its own play button (which the driver
  finds in the page's accessibility tree); a tap in the middle of the video only showed it. The
  one LOOK is the Ronaldo reel: Instagram draws its own notice over the video, so it never plays.
- Cards 31 of 31 under 1.5 s (median 340 ms, max 747 ms); Facebook oEmbed 200 with HTML.
- Zoom: Back, edge swipe (a short swipe stays), recycled cell, tab switch, relaunch and deleted
  card (fade) all land on their card, 316 to 606 ms per zoom.
- Memory: ten tabs, both embeds played together 78 s, each killed embed showed Tap to reload and
  played again 2 s after the reload, no jetsam, peak app footprint 73 MB (the simulator reports
  no memory limit, so "memory left" reads 0 there).

### Every screen of the Duo (msg-proofs-duo lane, 2026-12-04)

The Proofs plan on the iPhone Duo simulator closed (outer, 466x678 pt) and open (inner, 950x668
pt) and on an iPhone 17 simulator, iOS 27.2, the Mac's Wi-Fi. Simulators: these say the harnesses
and drivers hold on every screen, not that §14 passed on the Duo. LTE and a second region stay
not run.

| §14 condition | iPhone 17 | Duo outer | Duo inner |
|---|---|---|---|
| Instagram embeds (30) | PASS: 16 shown, 7 played, 6 fell back, 1 Instagram's notice | PASS, the same | PASS, the same |
| TikTok and YouTube embeds (8) | PASS: 8 played, no error 153 | PASS | PASS |
| Card build under 1.5 s | PASS: 31/31, median 298 ms, max 777 ms | PASS: median 250 ms, max 434 ms | PASS: median 274 ms, max 1120 ms |
| Facebook oEmbed | PASS: HTTP 200, embed HTML | PASS | PASS |
| Card-to-tab zoom | PASS: 5 cases, card moved 0 pt | PASS | PASS |
| Embeds and memory | PASS: 72 s live, peak 72 MB | PASS: 72 s live, peak 74 MB | PASS: 72 s live, peak 75 MB |
| Card build over LTE, second region | not run | not run | not run |

The mid-zoom tap is not run on any screen (XCUITest waits for the zoom to land).

What the first Duo run found, and why:

- **Black screenshots, open.** `app.screenshot()` reads the Duo's outer screen, which is off.
  The drivers now shoot the screen Plain is on and turn the picture upright.
- **Reels not tapped, and the inner walk ending on Instagram's wall.** The driver tapped the
  middle of the player's Play button, which lay under the embed's visible part on the Duo's
  short screens: the tap landed on the proof screen's own controls, and on the inner screen on
  "Full site", which opened the reel in a normal tab (Instagram's "Watch this reel in the app"
  wall is that page). Plain never crashed: XCTest restarts its runner after a failed assertion.
- **Playing was not measured.** WebKit's `requestMediaPlaybackState()` reads `playing` for media
  that is not paused, so also before it starts. Every earlier "played" and "both played 78 s"
  rested on it. With the sound signal, tap to playing is 217 to 1051 ms (not the 110 to 135 ms
  reported before, which was the first poll after the tap).
- **Two embeds never play at once.** The second embed's start pauses the first (its sound stops
  in the same second; YouTube shows paused). The memory proof now holds two live embeds, each
  with its own web content process, one playing, for 60 s (§14's wording follows). The driver had
  also tapped the first embed twice and never the second.
- **Back after a relaunch landed beside its card** (inner screen; the other screens hid it). The
  conversation is made at that Back, its cards had no pictures yet and grew when they arrived,
  after the zoom was aimed. A card now keeps its picture's place from its data. Each back zoom
  records how far its card moved while it ran; over a point fails.
- **The inner zoom failures were the driver's.** The first card on the short screen lay half
  under the header (the tap opened nothing), and Back being in the tree proved nothing where a
  top bar keeps it there, dimmed. The driver takes a card clear of the header and checks that
  the page is the screen.
- **Link 11** (a reel): Instagram draws its own notice in place of the video, with "View more on
  Instagram"; a tap opens the post. Read on all three screens: shown.
- A post page that adds history of its own (TikTok, a few seconds after loading) takes Back and
  the edge swipe for itself, as on any tab; the zoom back runs only from the tab's first page.

## Reviews (2026-12-04)

- Every screen of the Duo: three Codex code rounds (fixed: playing without the sound signal
  never counts, results carry the harness version and older ones are never scored by today's
  rules, a notice is read per run, the memory proof needs its ten tabs, a back zoom needs its
  card shift recorded). The zoom's motion is unchanged; 30 fps strips of open, Back and Back
  after relaunch read on both screens.
- Unattended run (round 2): three Codex code rounds, round 3 for the last fixes (fixed: the
  restore that passed when the install failed, results kept until pulled, TikTok and YouTube
  pass only by playing, a partial walk or a second tap never passes, skipped zoom cases fail the
  zoom, the embed test's time limit, a full-screen player closed so the run goes on).
- Plan: one Codex round (blocking findings taken in: `Messages` engine target for fetching, the
  isolated store on the device, region and network in every result, a real full-site path,
  WebKit processes measured from the Mac, the edge swipe keeping the pop's checks).
- Code: three Codex rounds, round 3 with no blocking finding (fixed: Back during a zoom, zoom
  ends revalidated against tab and switcher changes, transfers cancelled on every exit, taps
  inside the embed frame caught as exits, fresh measures per look, stale async results dropped).
- Design and motion (zoom): three Codex rounds, round 3 with no blocking finding (fixed: the
  card's picture shows through as the page shrinks, the header's paper stays during the zoom, one
  card leaves on Delete, Back keeps the conversation where it was).
- Open polish: the page's dissolve into the card could be shorter on a slow swipe; Delete's
  collapse uses the list's default animation. (Fixed: the card's picture now holds until the post
  page has loaded instead of fading into a blank page.)

## Not covered here

The other §14 proofs need the server, an account, the domain or TestFlight: APNs, event stream,
delivery under failure, bucket uploads, passkeys, Passport link, notifications and the
Notification Service Extension, sign-in and memory in the Share extension, the places row,
backup restore, load. The UX plan's device proofs (`messages-placement.md` §12) and the
notification proofs P1 to P13 also stay open.
