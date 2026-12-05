# Messages: rich previews (video and music cards)

Status: research and design, revision 1, 2026-12-05, branch `msg-rich-previews` (from
`messages`). No code. Companion to `docs/research/messages.md` (plan rev 3: §4 the card and
opening a post, §6 platforms, §8 the app, §9 privacy, §14 proofs) and
`docs/research/messages-placement.md` (strings and motion inventories).

Owner's ask (2026-12-05): "add nice things like, in the message thread, show a preview of the
video, or for music or Spotify a preview of the song with a player on the card."

## Bottom line

- **Videos open; music plays in place.** A video card stays a still picture with a play glyph
  (and its length where a documented source gives it). Tapping it opens the post, as now. No
  platform offers a lawful moving preview Plain can show in a bubble, and an inline video player
  in a bubble breaks YouTube's player rules on every phone and the owner's "YouTube opens its own
  page" decision (§1).
- **Apple Music songs get Plain's own mini player on the card:** play and pause, a 30-second
  progress ring. The 30-second preview is Apple's, found with the keyless iTunes Lookup API at
  the moment of the tap, streamed from Apple, never stored, with Apple's required attribution
  and link (§2.1).
- **Spotify songs play through Spotify's own small player, swapped into the card on tap.**
  Spotify's Developer Policy forbids its preview clips in messaging products (V.2.2) and new apps
  get no `preview_url` anyway; its embed (a "Widget") is allowed as Spotify draws it (§2.2).
- **Everything else** (SoundCloud, YouTube Music, albums and playlists) is a card that opens the
  post, as plan §4 already says (§2.3).
- **Privacy is unchanged on display:** a card still shows only what the sender put in the
  encrypted message. The platform is contacted only when the user taps play, and then without
  cookies or account, as opening a post already does (§3).
- **Audio:** a tapped preview is media the user asked for: it plays with the Silent switch on
  (Apple's rule for user-started media), pauses the user's own music and hands it back when it
  ends. One preview at a time; it stops when it leaves the screen or Plain leaves the
  foreground (§4).
- **No wire or storage change.** Everything the player needs comes from the card's URL and the
  fields the protocol already has (§6).

## 1. Video previews in the thread

### What could be shown, and why each is out or in

| Idea | Source | Verdict | Why |
|---|---|---|---|
| Still picture, play glyph | oEmbed `thumbnail_url` or Open Graph image, re-encoded and sent encrypted (plan §6) | **In (as now)** | Already the design. YouTube requires a playback thumbnail to be at least 120 × 70 px ([RMF](https://developers.google.com/youtube/terms/required-minimum-functionality)); every card picture is larger |
| Length pill ("4:13") | Vimeo oEmbed `duration` (its reference page did not render for this lane: the card-build proof confirms the field); YouTube: none keyless; Instagram, TikTok: none | **In where documented** | YouTube's oEmbed has no duration; the Data API needs a key and quota; reading it from YouTube's page is scraping, which YouTube's policies forbid (III.E.6, III.D.7 "Undocumented Services", [policies](https://developers.google.com/youtube/terms/developer-policies)) |
| YouTube storyboards or animated hover previews | Undocumented `storyboard_spec` and `an_webp` URLs in the player's own data | **Out** | Undocumented service and scraping (III.D.7, III.E.6). They also need a fetch on display |
| Instagram or TikTok motion preview | Open Graph has no video (plan §6 table); TikTok oEmbed returns only the iframe ([TikTok](https://developers.tiktok.com/doc/embed-videos/)) | **Out** | No documented source. The video file exists only in the embed's private data, and Meta's terms forbid extracting it (plan §6 "What is not possible") |
| A short silent clip made by the sender's phone | Recording the video | **Out** | Copying the platform's video (YouTube III.E.1 forbids storing audiovisual content; App Review 5.2.3 forbids downloading media from third-party sources without authorization, [guidelines](https://developer.apple.com/app-store/review/guidelines/)) |
| Tap to play inline, in the bubble | The official embed in a web view inside the cell | **Out for video** | YouTube: a player needs a 200 × 200 px viewport and nothing may sit in front of it ([RMF](https://developers.google.com/youtube/terms/required-minimum-functionality)); a 16:9 player 200 high is 356 wide, wider than any bubble on a 375-pt phone (the proof card is at most 268 wide there), and the bubble's rounded mask would cover its corners. The owner decided YouTube opens `m.youtube.com` (plan §4). Instagram's embed is a tall post with a header, not a player, and may not be hidden in parts. TikTok's embed is a full player with its own chrome. A web view per video cell would also cost a WebContent process each (plan §14 "Embeds and memory") |

### Decision per platform

| Platform | In the bubble | Tap |
|---|---|---|
| YouTube, Shorts | Picture (16:9, or 9:16 for `/shorts/`), play glyph, no length | `m.youtube.com` page in the child tab (owner, plan §4) |
| Vimeo | Picture, play glyph, length from oEmbed `duration` | Post frame with Vimeo's embed |
| Instagram reels | Picture, play glyph (from the URL: `/reel/`, `/tv/`), no length | Post frame |
| TikTok | Platform mark and author (from the URL); a poster only after the legal read (plan §6) | Post frame |
| X, Threads, Bluesky video | As their text or picture card; play glyph only when the card data says `video` | Post frame |

The length pill is the existing one in the proof card (`PostCardView.durationLabel`). The card
reserves its picture's place from its data, so nothing moves when the picture arrives (proofs,
"Back after a relaunch").

Phase 3's Reels-style paging (plan §4) is where moving video lives: full screen, one post at a
time, the official embed, after the user opens a post.

## 2. Music previews with a player on the card

### 2.1 Apple Music: Plain's native mini player

**Allowed, with conditions.** The iTunes Search and Lookup API is keyless and returns
`previewUrl`, "a URL referencing the 30-second preview file", with `trackName`, `artistName`,
`collectionName`, `artworkUrl100` and `trackTimeMillis`
([Apple](https://performance-partners.apple.com/search-api)). Its promotional content terms,
which are also the Developer Program License Agreement's terms for previews (DPLA 3.3.6(F),
[agreement](https://developer.apple.com/support/terms/apple-developer-program-license-agreement)),
require that a song preview:

1. is placed only where it promotes that content;
2. sits next to a badge that links to it in Apple Music or iTunes;
3. carries attribution that it was "provided courtesy of" Apple (iTunes in the Search API's
   text, Apple Music in the DPLA's);
4. "is streamed only, and not downloaded, saved, cached, or synchronized with video";
5. "is not used for independent entertainment value apart from its promotional purpose".

App Review 5.2.5 says the same: previews "may not be used for their entertainment value" and an
app that provides them "must display a link to the corresponding music". A friend's song card
with the song's preview and a link to it in Apple Music is the promotional use these terms
describe (Apple's own Messages app does it). The lawyer's read (plan §10) confirms this before
the Apple Music player is switched on in a public build; the alpha may use it.

**Not MusicKit.** The DPLA forbids calling MusicKit "for purposes unrelated to facilitating
access to Your end users' Apple Music subscriptions" and requires full songs whenever MusicKit
plays music (3.3.6(D)). A preview-only player for everyone, subscriber or not, is not that. So
Plain uses the Lookup API, which needs no entitlement, key or account action.

**How it works.**

- **Recognizer** (`BrowserCore`, pure): a `music.apple.com/<storefront>/album/<slug>/<albumId>?i=<songId>`
  or `music.apple.com/<storefront>/song/<slug>/<songId>` URL is an Apple Music song with that
  storefront and song id. Album, playlist, artist and video URLs are not songs: they get the
  ordinary card and open the post frame with Apple's embed (plan §6 tier A).
- **Sender, at card build** (plan §6 step 3): one Lookup request,
  `https://itunes.apple.com/lookup?id=<songId>&country=<storefront>&entity=song`, on the card
  fetcher's ephemeral session and limits. It fills `title` (track), `author` (artist), `caption`
  (album) and the picture: `artworkUrl100`, or the page's Open Graph image when the card is
  built from a live Plain tab and that image is square (±2 %) and larger. The preview URL is not
  put in the card (§3).
- **Recipient, on tap of Play only:** the same Lookup request, with the storefront from the URL
  (never the recipient's own region, which would tell Apple something new). The first result
  whose `kind` is `song` and whose `trackId` equals the URL's song id gives `previewUrl`.
  It is accepted only if it is `https`, has no user info or port, and its host ends in
  `.apple.com` or `.mzstatic.com` (`FixedChoices.musicPreviewHosts`). Anything else:
  unavailable.
- **Playback:** `AVPlayer` with an `AVURLAsset` made from that URL with no cookies
  (`AVURLAssetHTTPCookiesKey` empty). Never a download task, never a file, never Plain's cache.
  The item is dropped at stop. Plain writes nothing about the preview anywhere; whatever
  AVFoundation keeps in memory while streaming is the system's.
- **Attribution and link:** the card shows Apple Music's own icon, unmodified (the identity
  guidelines allow the icon in apps "where the Apple Music badge does not fit",
  [guidelines](https://marketing.services.apple/apple-music-identity-guidelines) §3), and the
  line "Preview courtesy of Apple Music". The icon and line together are one control: Listen on
  Apple Music, which opens the song's address (Plain's app-links handoff gives it to Apple Music
  when installed).
- **Rate limit:** the API allows about 20 calls a minute. Two calls per song (sender, then the
  tap) stay far under it. A refusal is "unavailable" for that tap.

### 2.2 Spotify: Spotify's own player, in the card

**What is not allowed.**

- **A native player for Spotify previews.** Spotify's Developer Policy (effective 15 May 2025,
  [policy](https://developer.spotify.com/policy)) V.2.2: "Audio Preview Clips may only be used to
  promote the underlying content and not for personalization or messaging products, podcasts or
  similar products." Plain Messages is a messaging product.
- **`preview_url` at all.** Since 27 November 2024, new Web API apps get no 30-second preview
  URLs ([Spotify](https://developer.spotify.com/blog/2024-11-27-changes-to-the-web-api)). The
  Web API would also need a client id shipped in the app.
- **Playing a Spotify link with Apple's preview** (matching by title and artist). Apple's terms
  require the Apple badge and a link to Apple Music next to the preview, so the card would
  promote Apple Music for a friend's Spotify link; a title match can pick the wrong recording;
  and the lookup tells Apple what the sender shared. A matching service (song.link, Odesli)
  would see every shared song. Out, for all three reasons.

**What is allowed.** Spotify's embed is a Widget. Widgets and preview clips may be shown to
listeners without Premium "to the extent such functionality is available through the Spotify
Platform" (policy IV.1). The Widget terms require the widget "in the form made available by
Spotify, without alteration" and forbid obscuring it "in any way"
([Widget terms](https://developer.spotify.com/documentation/embeds/terms) IV.3.a, IV.3.b). In
the pool's embed configuration (non-persistent store, no cookies) the embed plays 30-second
previews signed out (plan §6 table; unverified on the Duo, so a proof below).

**How it works.**

- **Recognizer:** `open.spotify.com/track/<id>` and `/episode/<id>` (also with an `/intl-xx/`
  prefix) play in place. Albums, playlists, artists and shows get the ordinary card and open the
  post frame with Spotify's 352-pt player.
- **Sender:** keyless oEmbed as now: `title` and the picture (`thumbnail_url`). Spotify's oEmbed
  has no artist field ([oEmbed](https://developer.spotify.com/documentation/embeds/reference/oembed));
  the artist goes in `author` only when the card is built from a live Plain tab whose Open
  Graph tags name it. No second fetch.
- **Width rule:** Spotify's 152-pt compact player needs a container at least 280 wide
  ([Spotify](https://developer.spotify.com/documentation/embeds/guides/creating-an-embed/)). A
  card narrower than 280 (`FixedChoices.inlineMusicEmbedMinWidth`; the 375-pt phones, the Duo
  inner screen's narrowest side pane) shows the ordinary card and opens the post frame. It never
  squeezes the widget.
- **On tap of Play:** the pool lends an embed web view (plan §6 configuration) with a host page
  from a fixed `spotify-inline` template: one iframe,
  `https://open.spotify.com/embed/<track|episode>/<id>`, 152 high and the card's width, nothing
  over it. It fades in over the native card once loaded, and the card's corner radius becomes
  12 pt, the radius Spotify's own embed code uses, so the mask cuts nothing off the widget.
- **Who presses play.** Plan §6: "Plain never presses play; YouTube may use its IFrame API."
  Spotify documents an iFrame API with `play()`, `pause()` and a `playback_update` event
  ([iFrame API](https://developer.spotify.com/documentation/embeds/references/iframe-api)). The
  design is one tap: Plain's Play loads the widget and calls `play()` through that API (its
  script loaded into the host page's page world after the tap; Plain's bridge lives in its own
  content world, which the script cannot reach). The inline web view alone allows media without
  a gesture inside the page, because it only exists after the user's tap. **If the Duo proof
  shows `play()` does not start audio**, the fallback is two taps: the widget appears with
  Spotify's play button where Plain's was (both trail the card's right edge), and the user taps
  it; the API is then not loaded.
- **Leaving:** the widget is released back to the pool (its process ends, so its audio ends)
  when the card leaves the screen, the conversation closes, Plain leaves the foreground, another
  preview starts, or a post opens (§4). The card returns to its idle look.

### 2.3 Other music platforms

| Platform | Decision | Why |
|---|---|---|
| YouTube Music | A YouTube card (same video id, canonical `youtube.com/watch?v=`); tap opens `m.youtube.com` (owner's YouTube rule); "Open on YouTube Music" in the long-press menu | YouTube forbids separating audio from video (III.I.7) and background players (III.I.9); an inline player in a bubble breaks the 200 × 200 rule (§1) |
| SoundCloud | Card from oEmbed; tap opens the post frame with SoundCloud's 166-pt widget. Inline later, after a device check | Its widget tries `window.open` (plan §6) and is taller than the compact Spotify player. Its API needs a registered client id and forbids file saving and offline access ([terms](https://developers.soundcloud.com/docs/api/terms-of-use)); the widget is the only player |
| Apple Music albums, playlists; Spotify albums, playlists, shows | Card; tap opens the post frame with the platform's full player | A tracklist is not a 30-second preview |
| Bandcamp, Deezer, Tidal, Audiomack | Open Graph card; full site | Not worth a player before the main three are proven |

## 3. Privacy

| Who | When | What is fetched | Who learns what |
|---|---|---|---|
| Sender's phone | Building the card (already in plan §6) | Apple Music: one iTunes Lookup. Spotify: oEmbed. On the ephemeral session, no cookies | The platform learns the sender's IP address and the song, as for any card |
| Recipient's phone | Showing the card | **Nothing.** Title, artist, album and picture come from the encrypted message | No one |
| Recipient's phone | Tapping Play on an Apple Music card | One Lookup, then the preview stream from Apple, no cookies, no account | Apple learns an IP address, the song id, the URL's storefront and the time. Not who sent it or that it came through Plain Messages beyond the app's user agent |
| Recipient's phone | Tapping Play on a Spotify card | The Spotify widget in the non-persistent store | Spotify learns an IP address, the track and that it was embedded by `plainbrowser.com` (the host page's base URL), as for an opened post |

Rules:

- **No preloading holds.** Nothing about a preview is fetched on display, on scroll, on a touch
  that does not end in Play, or ahead of the next card. Play counts as "the user opens that
  post" (plan §4).
- **The card never carries a preview URL.** A sender-chosen URL fetched by the recipient's phone
  would let any sender learn when and from where a friend listened (a tracking pixel), and
  Apple's preview URLs are Apple's to change. The recipient derives everything from the card's
  address with its own recognizer and checks the result's host (§2.1).
- **No third party** ever sees a shared song: no matching or unfurling service, no Plain server.
- **The privacy text** (`docs/privacy.md`, when Messages lands) gains one sentence: "When you
  play a song in a message, Plain gets the preview from that music service then, without your
  account." It fits the promise of plan §3.1: link cards are built on the phone, and the server
  learns nothing.

## 4. Audio behavior

One owner: `PreviewPlayer` (`FeatureUI`, main actor; it owns at most one preview, native or
widget). It is the only code that touches the audio session for previews.

### Session

| Rule | Value | Why |
|---|---|---|
| Category at Play | `.playback`, mode `.default`, no options | The user asked for this sound. Apple: "When a device is in silent mode, it plays only the audio that people explicitly initiate, like media playback" ([HIG, Playing audio](https://developer.apple.com/design/human-interface-guidelines/playing-audio)). `.playback` plays with the Silent switch set to silent ([Apple](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playback)) |
| Other audio | Interrupted, not ducked or mixed | Two songs at once is noise. Apple's Messages does the same for Apple Music bubbles |
| Handing back | At end or stop: `setActive(false, options: .notifyOthersOnDeactivation)`, then the category back to `.ambient` | HIG: "Let other apps know when your app finishes playing temporary audio." `.ambient` is Plain's resting category (intro soundtrack, `docs/research/intro-sound.md`), whose guard reads it |
| Paused | The session stays active for 10 s (`FixedChoices.previewPauseRelease`), then is handed back | A quick pause and play must not bounce the user's music on and off |
| Widget (Spotify) | WebKit manages the session itself while the widget plays (`docs/research/media-playback.md`) | Plain sets nothing for it |

The intro soundtrack's rule "never interrupt the user's audio" (`intro-sound.md`) is about
sound Plain starts on its own. A preview is started by the user's tap, so it may.

### Events

| Event | Behavior |
|---|---|
| Play on another card | The current preview stops (native: paused and dropped; widget: released); the new one starts |
| A widget or post embed starts its own media | WebKit takes the session; the native preview is interrupted, shows Paused |
| The native preview starts while a widget is live | The widget is released first |
| Card fully off screen for 1 s (`FixedChoices.previewOffscreenGrace`) | Stop. The grace keeps a bounce or a quick scroll-and-return from stopping it |
| Leaving the conversation, opening a post, opening the switcher | Stop. On the Duo's inner screen and iPad, where the conversation stays on screen beside a post, only the post's own media stops it (row above) |
| Plain enters the background, the screen locks | Stop. Plain has the `audio` background mode for pages (`media-playback.md`); previews never use it |
| App inactive (Control Center, a notification pulled down) | Keeps playing |
| Session interrupted (call, Siri, alarm; iOS 27's `didBecomeInactiveNotification`, as `intro-sound.md`) | Paused. **No automatic resume**: a 30-second clip restarting after a call surprises; the user taps Play |
| Headphones or AirPods removed (`oldDeviceUnavailable`) | Paused (HIG: "when disconnecting headphones, they expect playback to pause immediately") |
| Headphones or AirPods connected | Keeps playing on the new route |
| End of the preview | Ended: the ring finishes, the session is handed back |
| Network lost or stalled 10 s (`FixedChoices.previewStallTimeout`) | Unavailable for this tap: "You're offline." when the path is unsatisfied, else "Preview not available" |
| Fold, unfold, resize | Keeps playing if the card is still on screen after the new layout; else the off-screen rule |

### Lock screen, Control Center, AirPods

- While a native preview plays, it is published through `MPNowPlayingSession` with
  `automaticallyPublishesNowPlayingInfo`: title, artist, artwork, 30 s. Only play, pause and
  toggle commands are enabled, so AirPods' squeeze pauses it and Control Center shows what is
  playing instead of a blank Plain. Skip and seek are disabled (HIG: "If your app doesn't
  support certain controls, don't respond to them"). The session is cleared at stop.
- The lock screen never shows it: locking stops the preview.

### Haptics, VoiceOver

- **Haptics:** none for Play or Pause: the result is on screen (`ui-reference.md` haptics rule
  1). `failed` once when a tapped preview ends up unavailable (rule 2: an outcome after a wait).
  Nothing when a preview ends or is stopped by scrolling.
- **VoiceOver:** the card is one element. Label: "<title>, <artist>, song, Apple Music" (or
  "Spotify"). Custom actions in order: "Play Preview" or "Pause Preview", "Listen on Apple Music"
  (or "Open on Spotify"), then the card's existing ones (Copy Link, Reply, React). Value while
  playing or paused: "<n> seconds left". Magic Tap (two-finger double tap) pauses or resumes the
  current preview while one exists in the visible conversation; otherwise the system's default.
  VoiceOver speech ducks the preview, as iOS does for all `.playback` audio.

## 5. The design

### Card layouts

Music cards use the card width already in the proofs: `min(320, (W − 32) × 0.78)`, where W is
the conversation's width.

| Layout | When | Content (leading to trailing) | Height at default text |
|---|---|---|---|
| **Wide** | card ≥ 280 pt | Art 128 × 128 (`Radius.medium`), then a column: title (headline, 2 lines), artist (subheadline, secondary, 1 line), album (footnote, tertiary, 1 line), and at the column's foot the player button (trailing) and the attribution row (leading). Padding `Spacing.m` | 152 pt, the Spotify compact player's height, so the widget replaces it with no reflow |
| **Narrow** | card < 280 pt | Art 56 × 56 (`Radius.small`), title (2 lines), artist (1 line); player button trailing, vertically centered; attribution row under, full width | about 104 pt |
| **Accessibility sizes** | AX1 and larger | Art 56 on the first row with the player button trailing; title, artist and attribution below at full width, unlimited lines | grows |

- **Player button:** a 36-pt circle in the card's accent (Lagoon), the glyph in paper, a 44-pt
  hit area (`Metrics.tapTarget`). Its progress ring is 2 pt wide, 3 pt outside the circle, the
  accent at full strength over a track at 20 %.
- **Attribution row (Apple Music):** Apple Music's icon at 16 pt and "Preview courtesy of Apple
  Music" (caption 2, secondary). One control, 44 pt tall with its padding: Listen on Apple Music.
- **Spotify:** the Spotify mark at 16 pt and "Spotify" in the same row; the widget, once shown,
  carries Spotify's own attribution.
- Card body tap (outside the button and the attribution row): opens the post, as every card.
  Long press: the card menu of plan §4, with "Listen on Apple Music" or "Open on Spotify" as its
  "Open on <platform>".
- Dark mode, Increase Contrast and right-to-left follow the card's existing rules; the ring runs
  clockwise in both directions (it is a clock, not a reading direction).

### States

| State | Button glyph | Ring | Text | Enter by |
|---|---|---|---|---|
| Idle | `play.fill` | hidden | attribution row | default; after Ended's fade |
| Loading | `pause.fill` at once | track shown; after 0.4 s with no sound (`FixedChoices.previewSpinnerDelay`) a quarter arc turns (1 turn/s) | as idle | Play |
| Playing | `pause.fill` | fills linearly over the preview's real length (Core Animation, driven by the player's time) | as idle | first audible frame |
| Paused | `play.fill` | holds | as idle | Pause, interruption, route loss |
| Ended | `play.fill` | full, then fades out over 0.3 s | as idle | end of the preview; Play restarts from 0 |
| Unavailable | button hidden | hidden | "Preview not available" or "You're offline." in place of the attribution line for 4 s, then the attribution returns and the button with it | a failed Lookup, no `previewUrl`, a refused host, a player error, the stall timeout |
| Widget (Spotify) | Spotify's | Spotify's | Spotify's | the widget's first load |

Unavailable is per tap, never remembered: a later tap tries again.

### Motion

| Change | How | Reduce Motion |
|---|---|---|
| Play ↔ Pause glyph | SF Symbols `.replace` content transition (system) | the same (system) |
| Ring appears, disappears | opacity, `Motion.quick` (snappy 0.15) | the same |
| Ring progress | linear, the preview's time; a `CABasicAnimation` on `strokeEnd` from the current fraction to 1 over the time left, with the layer's speed set to 0 on pause and re-aimed on resume, seek or stall. No per-frame main-thread work | the same (it is information) |
| Loading arc | one turn a second, linear | opacity pulses between 40 % and 100 % instead |
| Ended | ring fades over 0.3 s, `Motion.cardReflow` timing | crossfade `Motion.crossfadeDuration` |
| Widget in | crossfade `Motion.crossfadeDuration` (0.2 s) once the iframe's load event arrives; the native card stays until then | the same |
| Widget out (released) | the native card crossfades back, 0.2 s | the same |
| Unavailable line | crossfade `Motion.quick` | the same |

No bounce, no pulse on playing, no waveform. The ring is the only moving thing, and it means
time.

### Sizes on every screen (`docs/device-matrix.md`)

| Row | Conversation width (pt) | Card width (pt) | Layout | Spotify in place |
|---|---|---|---|---|
| `se`, `mini` | 375 | 267.5 | Narrow | no: opens the post frame |
| `17` | 402 | 288.6 | Wide | yes |
| `air` | 420 | 302.6 | Wide | yes |
| `max` | 440 | 318.2 | Wide | yes |
| `duo-outer` | 466 | 320 | Wide | yes |
| `duo-inner` side pane | 250 to its maximum | 170 to 320 | by width | only at ≥ 280 |
| iPad (form or pane) | wider | 320 | Wide | yes |
| `se-ax3`, `17-xxxl` | — | as above | Accessibility or as above | as above |

### Strings (new)

| String | Where | Why it earns its place |
|---|---|---|
| "Preview courtesy of Apple Music" | Apple Music card | Required by Apple's terms (§2.1) |
| "Preview not available" | card, for 4 s | Names what failed; the card still opens |
| "Play Preview", "Pause Preview" | VoiceOver actions | The button's name |
| "Listen on Apple Music" | card menu, VoiceOver | Apple's badge wording |
| "<n> seconds left" | VoiceOver value | The ring, spoken |

"You're offline." and "Open on <platform>" exist. Nothing announces or explains previews.

### Signposts and budgets

| Signpost (`PerfSignposts`) | Kind | Budget (`perf/budgets.json`) |
|---|---|---|
| `messages.preview.play` | interval: Play tap to first audible frame | `previewAudibleMs`: 800 on the Duo over Wi-Fi (Lookup and stream start); LTE measured and logged, not gated |
| `messages.preview.feedback` | interval: Play tap to the glyph's first changed frame | within one frame (16 ms) |
| `messages.preview.pause`, `.resume`, `.stop` (with the reason) | event | — |
| `messages.preview.unavailable` (with the cause) | event | — |
| `messages.inlineEmbed.shown` | interval: Play tap to the widget's crossfade start | `inlineEmbedShownMs`: 1,500 on Wi-Fi |

- **Scrolling:** the existing hitch budgets in the 1,000-message conversation, run with a
  preview playing and with a live widget on screen: no new hitches.
- **Memory:** a native preview adds at most 10 MB to the app's footprint while it plays. The
  Spotify widget is one of the pool's embed web views and counts toward "at most two live"
  (plan §4); opening a post releases it first.
- **Launch and conversation open:** unchanged; no player object exists until the first Play.

## 6. Changes to the plan and specs

One line each; the lead applies them when merging.

- **Plan §4 "The card":** add "A song from Apple Music plays its 30-second preview on the card
  (Plain's player); a Spotify song plays in Spotify's own small player swapped into the card;
  other music and every video open the post (`messages-rich-previews.md`)."
- **Plan §4 "No preloading":** add "Play on a music card counts as opening the post."
- **Plan §6 step 3:** add "Apple Music songs: the keyless iTunes Lookup API by song id."
- **Plan §6 table, Spotify, Apple Music, SoundCloud row:** replace "logged-out playback is
  previews (unverified)" with "Spotify: widget only (Developer Policy V.2.2 forbids preview clips
  in messaging; no `preview_url` for new apps). Apple Music songs: native preview via Lookup on
  tap. SoundCloud: widget in the post frame."
- **Plan §6 step 4** stays as written: cards hold no remote URL; the preview URL is found on tap.
- **Plan §8 Performance:** add the budgets `previewAudibleMs` and `inlineEmbedShownMs`.
- **Plan §8 Signposts:** add play, pause, stop and unavailable for previews, and the inline
  embed.
- **Plan §9 Privacy:** add "Playing a song's preview asks that music service for it at the tap,
  without cookies or account."
- **Plan §10, lawyer's read:** add Apple's preview terms (promotional placement, attribution,
  streamed only) and Spotify's Widget terms in a messaging product.
- **Plan §14:** add the proof "Music previews on the Duo" (§7).
- **`docs/messages-protocol.md` §9 `card`:** no new member. Add a sentence: "For a music card,
  `title` is the track, `author` the artist and `caption` the album; whether a card can play a
  preview comes from the recipient's URL recognizer, never from the body. `duration_ms` is the
  video's length and is not set for music."
- **`docs/messages-api.md`:** no change.
- **`docs/messages-storage.md`:** no change. Player state lives in memory only; nothing about
  a preview is stored.
- **`docs/state-rules.md`:** the Messages control table gains the player button (shown in Idle,
  Loading, Playing, Paused, Ended; hidden in Unavailable and when the widget shows) and the
  attribution control.
- **`FixedChoices`:** `musicPreviewHosts`, `inlineMusicEmbedMinWidth` (280),
  `previewPauseRelease` (10 s), `previewOffscreenGrace` (1 s), `previewStallTimeout` (10 s),
  `previewSpinnerDelay` (0.4 s), `previewUnavailableHold` (4 s), each with its reason from this
  document.
- **`docs/privacy.md`:** the sentence of §3 when Messages ships.

## 7. Tests and proofs

### `swift test` (pure, no network)

- Recognizer: Apple Music song URLs (`/album/…?i=`, `/song/…`, other storefronts, extra query
  items), albums, playlists, artists, music videos; Spotify tracks and episodes with and without
  `/intl-xx/`, albums, playlists, shows; YouTube Music to the YouTube id; lookalike hosts refused.
- Lookup parser with fixtures: a song with `previewUrl`; no preview; a different `trackId`; a
  `kind` other than `song`; `http` URL; a host outside `musicPreviewHosts`; a URL with user info
  or port; an empty result; malformed JSON.
- `PreviewPlayer` state machine with a scripted player, clock and session: every row of §4's
  event table, two Plays on two cards, a Play while a widget is live, pause release after 10 s,
  the off-screen grace, the stall timeout, an interruption during Loading.
- Session policy on a fake session: the category, options and deactivation sequence for play,
  end, stop, pause and release; `.ambient` restored.
- Layout rule: Wide, Narrow and Accessibility chosen by width and text size; Spotify in place
  only at ≥ 280.

### UI tests (`-PlainTestMessages`, a scripted preview source, silent output)

- Every state of §5 on the matrix's quick rows (`se`, `17`, `max`, `duo-outer`, `duo-inner`)
  and `se-ax3`, `17-dark`, `17-motion`; read by the lead.
- VoiceOver labels, actions and value; Magic Tap.
- Scroll the card away while playing: Stop after the grace; scroll back: Idle.

### Simulator

The proofs' conversation (`ProofConversationViewController`) gains an Apple Music and a Spotify
card: a real Lookup and preview stream, and the real widget, on the Mac's network. Records
`previewAudibleMs`, `inlineEmbedShownMs` and whether the widget's `play()` started audio.

### On the Duo (lead's runs; proof "Music previews on the Duo")

Pass when all hold:

1. An Apple Music preview plays from one tap with the Silent switch on, over Wi-Fi under 800 ms;
   LTE time logged.
2. With Apple Music or Spotify (the apps) playing: the preview stops their music, and their
   music resumes when the preview ends.
3. Spotify's widget, signed out in the embed store, plays a 30-second preview with no login or
   app prompt; `play()` from the iFrame API starts it after Plain's tap, or the two-tap fallback
   is chosen.
4. Starting the widget pauses a playing native preview, and the reverse.
5. AirPods removed: paused. A call: paused, no resume. Lock: stopped.
6. A preview playing while scrolling the 1,000-message conversation: no new hitches.
7. A live widget with two post embeds requested: the widget is released first; the "Embeds and
   memory" proof still passes.

## 8. Things we will not do

- Extract, record or cache any platform's audio or video.
- Use YouTube storyboards, animated thumbnails, Spotify Canvas or any undocumented asset.
- Play a Spotify link with another service's preview, or ask a matching service.
- Preload a preview, a Lookup or a widget before Play.
- Keep playing in the background or on the lock screen.
- Add a setting for previews, autoplay, or "play in silent mode".

## Open questions for the owner

1. **A tapped preview pauses the music the user is already playing** and hands it back when the
   preview ends, as Apple's Messages does. This is the recommended behavior (§4); the
   alternative, mixing the preview over their music, makes both unlistenable. Recorded here
   because the intro's rule reads "never interrupt the user's audio".

## Sources

- Spotify Developer Policy, effective 15 May 2025: https://developer.spotify.com/policy
- Spotify Widget terms: https://developer.spotify.com/documentation/embeds/terms
- Spotify Web API changes, 27 November 2024: https://developer.spotify.com/blog/2024-11-27-changes-to-the-web-api
- Spotify embeds (sizes): https://developer.spotify.com/documentation/embeds/guides/creating-an-embed/
- Spotify oEmbed: https://developer.spotify.com/documentation/embeds/reference/oembed
- Spotify iFrame API: https://developer.spotify.com/documentation/embeds/references/iframe-api
- iTunes Search API and promotional content terms: https://performance-partners.apple.com/search-api
- Apple Developer Program License Agreement 3.3.6(D) MusicKit, 3.3.6(F) Apple Music Feed:
  https://developer.apple.com/support/terms/apple-developer-program-license-agreement
- App Review Guidelines 4.5.2, 5.2.3, 5.2.5: https://developer.apple.com/app-store/review/guidelines/
- Apple Music Identity Guidelines: https://marketing.services.apple/apple-music-identity-guidelines
- HIG, Playing audio: https://developer.apple.com/design/human-interface-guidelines/playing-audio
- AVAudioSession `.playback`: https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playback
- YouTube Required Minimum Functionality: https://developers.google.com/youtube/terms/required-minimum-functionality
- YouTube API Services Developer Policies: https://developers.google.com/youtube/terms/developer-policies
- TikTok embeds: https://developers.tiktok.com/doc/embed-videos/
- SoundCloud API terms (effective 30 March 2024): https://developers.soundcloud.com/docs/api/terms-of-use

All read 2026-12-05.

## Review history

(Filled in after the Codex rounds.)
