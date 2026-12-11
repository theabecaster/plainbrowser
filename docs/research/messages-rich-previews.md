# Messages: rich previews (video and music cards)

**Partly built (2026-12-09):** video cards (a still picture with a play glyph, and the length
where the source gives it: `Messages/CardBuilder.swift`, `isVideo`, `durationSeconds`). The
Apple Music and Spotify players are not built; they wait on the lawyer's read, as below.

Original status: research and design, revision 4, 2026-12-05, branch `msg-rich-previews` (from
`messages`). No code. Companion to `docs/research/messages.md` (plan rev 3: §4 the card and
opening a post, §6 platforms, §8 the app, §9 privacy, §10 the lawyer's read, §14 proofs) and
`docs/research/messages-placement.md` (strings and motion inventories). Revisions 2 to 4 answer
Codex rounds 1 to 3 (Review history).

Owner's ask (2026-12-05): "add nice things like, in the message thread, show a preview of the
video, or for music or Spotify a preview of the song with a player on the card."

## Bottom line

- **Videos open; songs play in place.** A video card stays a still picture with a play glyph,
  and its length where a documented source gives it (Vimeo). Tapping it opens the post, as now.
  No platform offers a documented moving preview, and the owner decided YouTube opens its own
  page (§1).
- **Apple Music songs get Plain's own mini player:** play, pause and a progress ring over the
  30-second preview. The preview is Apple's, found with the keyless iTunes Lookup API at the
  tap, streamed, never stored (§2.1).
- **Spotify songs play in Spotify's own compact player,** swapped into the card at the tap.
  Spotify forbids its preview clips in messaging products, so a native Spotify player is out;
  its embed is drawn and played by Spotify (§2.2).
- **Both players are designed now and switched on only after the lawyer's read** (plan §10)
  names the license each rests on and its exact attribution. Until then, music cards are
  ordinary cards that open the post, as plan §4 already says, and every Spotify item opens
  `open.spotify.com` itself (one gate for Spotify's widget everywhere, §2.2). Not in the alpha
  before that read.
- **Everything else** (SoundCloud, YouTube Music, albums, playlists, podcasts) opens the post.
- **Privacy on display is unchanged:** a card shows only what the sender put in the encrypted
  message. The music service is contacted only at Play (§3).
- **Audio:** a tapped preview plays with the Silent switch on (Apple's rule for user-started
  media) and pauses the user's own music. One preview at a time; it stops when it leaves the
  screen or Plain leaves the foreground (§4).
- **No wire or storage change** (§6).

## 1. Video previews in the thread

### What could be shown

| Idea | Source | Verdict | Why |
|---|---|---|---|
| Still picture, play glyph | oEmbed `thumbnail_url` or Open Graph image, re-encoded and sent encrypted (plan §6) | **In (as now)** | Already the design. YouTube requires a playback thumbnail of at least 120 × 70 px ([RMF](https://developers.google.com/youtube/terms/required-minimum-functionality)); card pictures are larger |
| Length ("4:13") | Vimeo oEmbed `duration` (its reference page did not render for this lane; the card-build proof confirms the field). YouTube, Instagram, TikTok: none keyless | **In where documented** | YouTube's oEmbed has no duration; the Data API needs a key; reading YouTube's page for it is scraping (developer policies III.E.6 and III.D.7, [policies](https://developers.google.com/youtube/terms/developer-policies)) |
| YouTube storyboards, animated hover previews | Undocumented URLs in the player's own data | **Out** | Undocumented service and scraping (III.D.7, III.E.6); also a fetch on display |
| Instagram or TikTok motion | Open Graph has no video (plan §6); TikTok's oEmbed returns only the iframe ([TikTok](https://developers.tiktok.com/doc/embed-videos/)) | **Out** | No documented source; the file exists only in the embed's private data, which Meta's terms forbid extracting (plan §6) |
| A clip recorded by the sender's phone | Copying the video | **Out** | YouTube III.E.1 forbids storing audiovisual content; App Review 5.2.3 forbids saving media from third-party sources without authorization ([guidelines](https://developer.apple.com/app-store/review/guidelines/)) |
| Tap to play inline in the bubble | The official embed in a web view in the cell | **Out, by product choice** | The owner decided YouTube opens `m.youtube.com` (plan §4). A YouTube player needs a 200 × 200 px viewport with nothing in front of it ([RMF](https://developers.google.com/youtube/terms/required-minimum-functionality)), so the bubble's rounded mask could not clip it; Instagram's embed is a tall post, not a player; TikTok's is a full player with its own chrome. Each live embed also counts toward the pool's two (plan §4). Phase 3's Reels-style paging is where moving video lives |

### Decision per platform

| Platform | In the bubble | Tap |
|---|---|---|
| YouTube, Shorts | Picture (16:9, or 9:16 for `/shorts/`), play glyph, no length | `m.youtube.com` in the child tab (owner, plan §4) |
| Vimeo | Picture, play glyph, length | Post frame |
| Instagram reels | Picture, play glyph (from the URL: `/reel/`, `/tv/`), no length | Post frame |
| TikTok | Platform mark and author (from the URL); a poster only after the legal read (plan §6) | Post frame |
| X, Threads, Bluesky video | Their text or picture card; play glyph when the card says `video` | Post frame |

### Glyph and length on the picture

The proof card (`PostCardView`) draws a white glyph and a fixed 12-pt length with shadows only.
On a bright picture that fails. The production card:

- **Play glyph:** `play.fill`, white, centered on a 44-pt circle of black at 45 % (a fixed dark
  backing in both appearances, since it sits on a photo).
- **Length:** caption 2, monospaced digits, white, in a capsule of black at 55 %, `Spacing.s` from
  the picture's bottom trailing corner. It scales with Dynamic Type up to AX1 and stops there (it
  sits on the picture). Under Increase Contrast both backings go to 70 %.
- **Header:** the platform mark and the author stay on one line while they fit; when the author
  would be cut below 8 characters, the author moves under the mark (two lines).
- **VoiceOver:** the card's label gains "video" and the length in words: "YouTube, video, 4
  minutes 13 seconds, <title>".

## 2. Music previews with a player on the card

### 2.1 Apple Music: Plain's native mini player

**The source.** The iTunes Search and Lookup API is keyless and returns `previewUrl`, "a URL
referencing the 30-second preview file", with `trackName`, `artistName`, `artworkUrl100` and
`trackTimeMillis` ([Apple](https://performance-partners.apple.com/search-api)). Its
promotional content terms require that a song preview:

1. is placed only where it promotes that content;
2. is "proximate to a 'Download on iTunes' or 'Download on App Store' badge (as approved by
   Apple)";
3. carries attribution that it is "provided courtesy of iTunes";
4. "is streamed only, and not downloaded, saved, cached, or synchronized with video";
5. "is not used for independent entertainment value apart from its promotional purpose".

App Review 5.2.5 adds: previews "may not be used for their entertainment value" and an app that
provides them "must display a link to the corresponding music in iTunes or Apple Music".

**Which license.** Two Apple texts cover previews in an app, with different badges and
attribution: the Search API's promotional terms above, and DPLA 3.3.6(F) for the Apple Music
Feed API ("provided courtesy of Apple Music", an Apple Music badge,
[DPLA](https://developer.apple.com/support/terms/apple-developer-program-license-agreement)).
This design uses the Lookup API, so the Search API terms apply. Their badge wording ("Download on
iTunes") predates Apple Music, and "as approved by Apple" leaves the current badge open. **The
lawyer's read decides the license, the badge and the attribution string before the player is
switched on, in any build including TestFlight.** Apple's own Messages showing previews grants
Plain nothing.

**Not MusicKit.** DPLA 3.3.6(D) forbids calling MusicKit "for purposes unrelated to facilitating
access to Your end users' Apple Music subscriptions" and requires full songs whenever MusicKit
plays music. A preview player for everyone is neither.

**No Apple page is read.** App Review 4.5.1 forbids scraping Apple's sites. Every Apple Music
card, song or not, is built from the Lookup API, never from `music.apple.com`'s Open Graph tags,
also when shared from a live Plain tab.

**How it works.**

- **Recognizer** (`BrowserCore`, pure): a URL on host `music.apple.com` exactly, path
  `/<storefront>/album/<slug>/<albumId>` with a single query item `i=<songId>`, or
  `/<storefront>/song/<slug>/<songId>`, is a song. `storefront` is two lowercase ASCII letters;
  ids are 1 to 12 ASCII digits with no leading zero; a duplicate `i` or a non-digit is not a
  song (the card is ordinary). Other query items are ignored and never forwarded. Album,
  and artist URLs are ordinary cards built from Lookup by their id. A URL Lookup does not
  document (playlists) or that returns nothing gets the URL-only card (plan §4's fallback: the
  mark, the address, "Apple Music playlist"); Apple's page is still never read.
- **Lookup request, built only from those validated values:**
  `https://itunes.apple.com/lookup?id=<songId>&country=<storefront>&entity=song`. On the card
  fetcher's ephemeral session (no cookies, no cache) with its limits, plus: no redirect is
  followed (a 3xx is a failure), the body is read to at most 64 KiB, 5 s total.
- **Sender, at card build:** the first result with `kind` `song` and `trackId` equal to the
  song id fills `title` (track), `author` (artist) and the picture (`artworkUrl100`, the size
  the API documents; it is soft at 3×, and no larger size is documented). Album name and
  duration are not sent. The preview URL is not put in the card (§3).
- **Recipient, on Play only:** the same request, with the URL's storefront (never the
  recipient's own region, which would tell Apple something new). The matching result's
  `previewUrl` is accepted only if it is `https`, has no user info or port, and its host ends in
  `.apple.com` or `.mzstatic.com` (`FixedChoices.musicPreviewHosts`).
- **Streaming under Plain's control:** the `AVURLAsset` uses a private URL scheme whose
  `AVAssetResourceLoader` delegate fetches the real URL on an ephemeral session. Every redirect
  must stay `https` within `musicPreviewHosts`, or loading fails; at most 3 redirects; at most
  4 MiB in all (30 s of AAC is about 1 MiB); 10 s without bytes fails. Bytes are handed to
  AVFoundation from memory and never written to disk or a cache. The item and its loader are
  dropped at stop. The sender controls only digits in the URL, never a host, so a sender cannot
  make the recipient's phone fetch anything but Apple's Lookup.
- **Rate limit:** the API allows about 20 calls a minute. Plain sends at most one Lookup per song
  per 10 s and at most 10 a minute per device (`FixedChoices.musicLookupLimit`); beyond that,
  Play is "Preview couldn't play." for that tap.
- **Attribution and link:** the card's attribution row is the approved badge or icon and the
  approved line (placeholder until the lawyer's read: Apple Music's icon at 16 pt and "Preview
  courtesy of Apple Music"). The row is one control that opens the song's address (Plain's
  app-links handoff gives it to Apple Music when installed).

### 2.2 Spotify: Spotify's own player, in the card

**Not allowed.**

- **A native player for Spotify previews.** Developer Policy V.2.2 (effective 15 May 2025,
  [policy](https://developer.spotify.com/policy)): "Audio Preview Clips may only be used to
  promote the underlying content and not for personalization or messaging products, podcasts or
  similar products." Plain Messages is a messaging product.
- **`preview_url`.** New Web API apps get no 30-second preview URLs since 27 November 2024
  ([Spotify](https://developer.spotify.com/blog/2024-11-27-changes-to-the-web-api)).
- **A Spotify link played with Apple's preview** (matching by title and artist). Apple's terms
  put an Apple badge next to the preview, so the card would promote another service for a
  friend's Spotify link; a title match can pick the wrong recording; the lookup tells Apple what
  was shared. A matching service (song.link, Odesli) would see every shared song. Out.

**Unresolved, so gated.** Spotify's embed is a Widget, governed by the Widget terms: shown "in
the form made available by Spotify, without alteration", never obscured
([Widget terms](https://developer.spotify.com/documentation/embeds/terms) IV.3.a, IV.3.b).
Policy IV.1 lets Widgets and preview clips reach listeners without Premium. Whether V.2.2's
messaging clause also reaches a Widget's own previews is not settled by the text. The same
question already applies to the plan's post frame, which shows Spotify's embed in a messaging
product (plan §6 tier A). **One gate, `spotifyWidgetCleared`, covers every place Plain would
show Spotify's widget:** the inline player, the post frame and a post tab restored after a
relaunch. Until the lawyer's read clears it, and if it is denied, every Spotify item (tracks,
albums, playlists, episodes, shows, artists) opens `open.spotify.com` itself in the child tab,
with the user's ordinary protections, and no widget is ever created.

**How it works (once cleared).**

- **Recognizer:** host `open.spotify.com`, path `/track/<id>` with an optional `/intl-xx/`
  prefix; `id` is 22 base-62 characters. Only tracks play in place. Episodes, albums, playlists,
  artists and shows open the post frame (an episode's widget plays the episode, not a 30-second
  song preview; deferred).
- **Sender:** keyless oEmbed as now: `title` and the picture. Spotify's oEmbed has no artist
  ([oEmbed](https://developer.spotify.com/documentation/embeds/reference/oembed)); `author` is
  set only when the card is built from a live Plain tab whose Open Graph tags name the artist.
- **Card shape:** the Spotify card is a 152-pt player area (native: art, title, artist, Play)
  over a native bottom row (the Spotify mark, "Spotify", and, while the widget shows, a Close
  Preview button, `xmark`). Only the player area is ever swapped for the widget; the bottom row
  stays native, so the message's long-press menu (Reply, React, Copy Link, Open on Spotify,
  Close Preview) and its VoiceOver actions are always reachable.
- **Eligibility, checked at every layout:** the card is at least 280 pt wide (Spotify's compact
  player needs it, [Spotify](https://developer.spotify.com/documentation/embeds/guides/creating-an-embed/);
  `FixedChoices.inlineMusicEmbedMinWidth`) and the native player area, in every state including
  Failed, fits in 152 pt at the current text size and language (§5). Otherwise the card's Play is absent and a tap opens the post frame.
- **On Play:** a new embed web view (plan §6 configuration) with **a fresh non-persistent data
  store of its own**, created for this play and discarded at release: nothing it holds survives
  the play or is shared with tabs, posts or another play, and no cookie or login from the
  browser is ever imported. Its host page (fixed `spotify-inline` template) holds one iframe,
  `https://open.spotify.com/embed/track/<id>`, 152 high and the card's width, nothing over it, no
  theme parameter. The widget fades in over the native card once the iframe has loaded; the
  card's corner radius becomes 12 pt, the radius Spotify's own embed code uses, so the mask cuts
  nothing off it.
- **Who presses play.** Plan §6 says Plain never presses play and YouTube may use its IFrame API.
  Spotify documents an iFrame API with `play()`, `pause()` and `playback_update`
  ([iFrame API](https://developer.spotify.com/documentation/embeds/references/iframe-api)). The
  plan line becomes: "Plain never presses play itself; after the user's own tap it may start
  playback through a platform's documented player API (YouTube's IFrame API, Spotify's iFrame
  API)." Mode **one tap:** the API script is loaded into the host page's page world after the
  tap (Plain's bridge lives in its own content world, which page scripts cannot reach); the
  inline view alone allows media without an in-page gesture, since it exists only after the
  user's tap; Plain calls `play()` once. Mode **two taps**, chosen by the Duo proof if `play()`
  does not start audio: no API script; the widget appears and the user taps Spotify's own play
  button, which sits where Plain's was (both at the card's trailing edge).
- **Release** (the widget's audio ends with it): `pauseAllMediaPlayback`, then the web view is
  removed and destroyed, never returned to a pool, and its data store dropped. Release happens
  when the card has been off screen for the grace (§4), the conversation closes, a post opens on
  any screen, Plain leaves the foreground, another preview starts, the card loses eligibility
  after a resize or text size change, or the message is deleted or unsent. The card returns to
  Idle at the same scroll anchor; Plain never navigates on its own.
- **Budget:** the inline widget counts toward the pool's global two live embed web views (plan
  §4). Creating it first takes a reservation from the pool, atomically; a view being released
  keeps its slot until its teardown completes. When both slots are taken (two post embeds, which
  only the Duo's inner screen or an iPad can show beside a conversation), the reservation
  releases the post embed least recently touched, which shows its card picture and "Tap to
  reload" (plan §8's killed-embed recovery). A post opening releases a live widget first. So
  the order of opening never exceeds two.

### 2.3 Other music

| Platform | Decision | Why |
|---|---|---|
| YouTube Music | A YouTube card for the same video id; tap opens `m.youtube.com` (owner's YouTube rule); "Open on YouTube Music" in the long-press menu | YouTube forbids separating audio from video (III.I.7) and background players (III.I.9) |
| SoundCloud | Card from oEmbed; tap opens the post frame with SoundCloud's widget | Its widget tries `window.open` (plan §6) and is taller than Spotify's compact player. Its API needs a registered client id and forbids file saving and offline access ([terms](https://developers.soundcloud.com/docs/api/terms-of-use)). Inline later, after a device check |
| Apple Music albums, playlists; Spotify albums, playlists, shows, episodes | Card; tap opens the post frame | A tracklist or an episode is not a 30-second song preview |
| Bandcamp, Deezer, Tidal, Audiomack | Open Graph card; full site | Later, if ever |

## 3. Privacy

| Who | When | Fetches | Who learns what |
|---|---|---|---|
| Sender's phone | Building the card (plan §6) | Apple Music: one Lookup. Spotify: oEmbed. Ephemeral session, no cookies | The service learns the sender's IP address and the item, as for any card |
| Recipient's phone | Showing the card, scrolling, a touch that does not end in Play | **Nothing.** Title, artist and picture come from the encrypted message | No one |
| Recipient's phone | Play on an Apple Music card | One Lookup, then the preview stream, from Apple's hosts only; no cookies, no account | Apple learns an IP address, the song id, the URL's storefront, the time and Plain's user agent |
| Recipient's phone | Play on a Spotify card | Spotify's widget and whatever it loads, in a fresh store discarded after the play | Spotify (and services its player loads) learn an IP address, the track, that it was embedded under `plainbrowser.com`, and the time. Separate plays share no cookies or storage; Spotify can still correlate plays by IP address |

Rules:

- **No preloading holds.** Nothing about a preview is fetched before Play. Play counts as "the
  user opens that post" (plan §4).
- **The card never carries a preview URL.** A sender-chosen URL fetched by the recipient would
  let any sender learn when and from where a friend listened. The recipient builds every request
  from validated ids in the card's address (§2.1, §2.2).
- **No matching or unfurling service** and no Plain server ever sees a shared song. The only
  parties are the music service the link names and what its own player loads.
- **Privacy text** (`docs/privacy.md`, when Messages ships): "When you play a song in a message,
  Plain gets it from that music service at that moment. Apple Music previews come straight from
  Apple, with no cookies. Spotify's player runs in a space of its own that starts empty and is
  erased when it stops: your logins and cookies never reach it, though Spotify and the services
  its player uses see the request." It fits plan §3.1.

## 4. Audio behavior

One owner, `PreviewPlayer` (`FeatureUI`, main actor, UI state only). Audio session calls go
through one serial `PreviewAudioSession` actor off the main thread.

- **Identity:** a play is keyed by the message's (conversation id, sender account id, client
  id), since client ids are unique only per sender (protocol §9), plus a fresh playback token
  (UUID) per Play. Every asynchronous result (Lookup, loader, widget event, timer) carries the
  token; one that is not the current token is dropped, and its work cancelled.
- **Cells:** the player's view belongs to the controller, not the cell. `prepareForReuse`
  detaches it at once; a configured cell asks the controller for its message's state and
  re-attaches only if the key matches. A terminal transition (Stop, Release, Failed, Ended)
  cancels the Lookup task, the loader and the widget load, and invalidates the token's timers.
- **Session authority:** the actor holds an ownership epoch. Activation and deactivation are
  commands carrying the epoch, checked inside the actor immediately before the side effect, with
  no suspension between check and act. Two operations end an epoch, each atomic inside the
  actor: **finish** (End, Stop, Failed, the pause deadline) deactivates when the hand-back rule
  below allows it and retires the epoch in the same step; **handoff** (a web view's media, a new
  Play) retires the epoch without deactivating. A retired epoch can never activate or deactivate
  again, so no late cleanup runs.

### Session

| Rule | Value | Why |
|---|---|---|
| Category at Play (native) | `.playback`, mode `.default`, no options, then `setActive(true)` | User-started media. HIG: in silent mode the device "plays only the audio that people explicitly initiate, like media playback" ([HIG](https://developer.apple.com/design/human-interface-guidelines/playing-audio)); `.playback` plays with the Silent switch on ([Apple](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playback)) |
| Other apps' audio | Interrupted, not ducked or mixed | Two songs at once is noise |
| Handing back | At End or Stop, and 10 s after a Pause (`FixedChoices.previewPauseRelease`): `setActive(false, options: .notifyOthersOnDeactivation)`, **only if** the epoch is still the actor's and no Plain web view has media playing (the pool's media signal, the one the proofs use). The pause deadline is cancelled by Resume and fires only while the player is still Paused. Resume after a release activates the session again through the actor, then plays | HIG: "Let other apps know when your app finishes playing temporary audio." Never deactivate under a page that is playing |
| Category afterwards | Left as is; Plain does not restore `.ambient` | The soundtrack sets its own category before it starts (`intro-sound.md`), and intros run only at a cold launch with Messages closed |
| Widget (Spotify) | WebKit manages the session while the widget plays (`media-playback.md`) | Plain sets nothing for it |

The intro's rule "never interrupt the user's audio" is about sound Plain starts by itself. A
preview starts from the user's tap (open question 1).

### Handoffs

- **Native preview starts:** every live widget is released, and `pauseAllMediaPlayback` is
  called on every web view the pool holds (tabs and posts); the session is activated only after
  every completion handler has returned.
- **Accepted limit:** WebKit's media runs in its own process. If a page starts sound in the same
  instant the actor deactivates, the order is the system's; the next media signal pauses or
  stops the preview and nothing is deactivated after it. A device test drives this race.
- **Any web view becomes audible** (the pool's signal): a native preview pauses (it does not rely
  on an audio-session interruption between processes).
- **Another card's Play:** the current preview stops (native: paused and dropped; widget:
  released), then the new one starts.

### Events

| Event | Native preview | Widget |
|---|---|---|
| Card off screen for 1 s (`FixedChoices.previewOffscreenGrace`) | Stop | Release |
| Leaving the conversation, opening the switcher | Stop | Release |
| Opening a post | Phones: Stop. Duo inner screen and iPad, conversation still visible: keeps playing until the post's media is audible | Release (every screen) |
| Plain enters the background, the screen locks | Stop | Release |
| App inactive (Control Center, a notification) | Keeps playing | Keeps playing |
| Session interrupted (call, Siri, alarm; iOS 27's `didBecomeInactiveNotification`, as `intro-sound.md`) | Pause; **no automatic resume** | WebKit's behavior |
| Headphones or AirPods removed (`oldDeviceUnavailable`) | Pause (HIG: "they expect playback to pause immediately") | WebKit's behavior |
| Headphones connected | Keeps playing on the new route | the same |
| Pause tapped while Loading | Cancel: Idle, nothing more fetched | — |
| No bytes for 10 s (`FixedChoices.previewStallTimeout`) | Failed (§5) | — |
| Widget not loaded 10 s after Play | — | Release, Failed |
| Fold, unfold, resize, text size | Keeps playing if the card is on screen after layout | Release if the card lost eligibility; else keeps playing |
| Message deleted or unsent | Stop | Release |

### Lock screen, Control Center, AirPods

- While a native preview plays it is published through `MPNowPlayingSession` with
  `automaticallyPublishesNowPlayingInfo`: title, artist, artwork, the preview's length. Only
  play, pause and toggle are enabled, so AirPods pause it and Control Center shows it. Skip and
  seek are disabled (HIG: "If your app doesn't support certain controls, don't respond to
  them"). Cleared at stop. The lock screen never shows it, since locking stops it.

### Haptics

- None for Play, Pause or Stop: the result is on screen (`ui-reference.md` haptics rule 1).
- `failed` once when a Play the user started ends in Failed after a wait, only if the card is
  still on screen, Plain is in the foreground and the play was not cancelled; nothing from
  keyboard or pointer actions (`Haptic.withoutFeedback`). A row in `docs/research/haptics.md`
  and its check in `haptics-checklist.md`.

## 5. The design

### Card layout

Music cards use the proof card width, `min(320, (W − 32) × 0.78)` for a conversation W wide.

```
┌───────────────────────────────────────┐
│ ┌──────┐  Title of the Song That       │
│ │ art  │  Wraps to Two Lines           │
│ │  64  │  Artist                       │
│ └──────┘                               │
│ [mark] Preview courtesy of …     ( ▶ ) │
└───────────────────────────────────────┘
```

- **Top row:** art 64 × 64 (`Radius.medium`; 48 × 48 when the card is under 240 pt), then title
  (headline, at most 2 lines) and artist (subheadline, secondary, 1 line). No album: it does not
  earn the space.
- **Bottom row, full width:** the attribution row leading (one control), the player button
  trailing, 44 pt tall. When the attribution does not fit on one line beside the button (narrow
  cards, long localized text), it takes its own full-width row, wrapping, above a row holding the
  button alone at the trailing edge.
- Padding `Spacing.m`, rows `Spacing.s` apart. At default text the card is 12 + 64 + 8 + 44 + 12
  = 140 pt. A Spotify card's player area (art, text, Play) is held at 152 pt, the compact
  widget's height, so the swap does not reflow; its bottom row stays (§2.2). Missing art: the platform's mark on a tinted square. Missing artist: the title alone.
- **Stacked:** from the text size where the top row's text would need more than its two plus one
  lines (in practice XXXL and the accessibility sizes) the art goes above the text at full width
  up to 120 pt, and every line is unlimited. A stacked card is taller than 152 pt, so Spotify
  cards are not eligible to play in place and open the post frame.
- **Player button:** a 36-pt circle in the accent (Lagoon), the glyph in paper, a 44-pt hit area
  (`Metrics.tapTarget`). Its ring is 2 pt wide, 3 pt outside the circle: the accent over a track
  of the accent at 20 %.
- **Direction:** art and attribution leading, the button trailing, mirrored in right-to-left.
  The ring runs clockwise in both directions: it is a clock.
- **Dark mode, Increase Contrast:** the card's existing colors; the ring's track rises to 35 %
  under Increase Contrast. The Spotify widget keeps Spotify's own colors in both appearances.
- **Taps:** the button plays or pauses; the attribution row opens the song on the service; the
  rest of the card opens the post, as every card. Long press: the card menu of plan §4, whose
  "Open on <platform>" is "Listen on Apple Music" or "Open on Spotify".

### States (native player; the Spotify card's states before the widget shows)

| State | Glyph | Ring | Text row | Enter by |
|---|---|---|---|---|
| Idle | `play.fill` | hidden | attribution | default; after Ended |
| Loading | `stop.fill` (tap cancels) | track; after 0.4 s with no sound (`FixedChoices.previewSpinnerDelay`) a quarter arc turns once a second | attribution | Play |
| Playing | `pause.fill` | fills over the item's loaded duration, clockwise | attribution | the player's time first moves past 0 |
| Buffering | `pause.fill` | progress holds; the quarter-arc runs over it after 0.4 s | attribution | the player waits for data after Playing |
| Paused | `play.fill` | holds | attribution | Pause, interruption, route loss |
| Ended | `play.fill` | full, fades out over 0.3 s, then Idle | attribution | end of the item; Play restarts at 0 |
| Failed | `play.fill` (tap retries) | hidden | one line under the title row, kept until the next Play or the card leaves the screen: "No preview available." (no matching song, no `previewUrl`, not in this storefront), "You're offline." (no network path), "Preview couldn't play." (anything else) | any failure of §2 or §4 |

The attribution row and the card's destination never disappear. Failed is never remembered.
In the Spotify card, once the widget has faded in, the widget's own controls and states are the
player; Plain draws none over it.

### Motion

| Change | How | Reduce Motion |
|---|---|---|
| Glyph change | SF Symbols `.replace` content transition | crossfade, `Motion.crossfadeDuration` |
| Ring appears, disappears | opacity, `Motion.quick` (snappy 0.15) | the same |
| Ring progress | linear in the item's time: a `CABasicAnimation` on `strokeEnd` from the current fraction to 1 over the time left; layer speed 0 on pause or buffering, re-aimed on resume. No per-frame main-thread work | the same (it is information) |
| Loading or buffering arc | one turn a second | a still quarter arc |
| Ended | ring fades over 0.3 s | crossfade, `Motion.crossfadeDuration` |
| Widget in, widget out | crossfade, `Motion.crossfadeDuration` (0.2 s) | the same |
| Failed line in and out | crossfade, `Motion.quick`; the card grows or shrinks by the line (it wraps, any number of lines) with `Motion.cardReflow`, anchored so the player button keeps its place on screen and the conversation's scroll anchor holds; the same rule both ways | crossfade, no growth animation, the same anchor |

No bounce, no waveform, no pulse while playing. The ring is the only moving thing and it means
time.

### VoiceOver

- **Native player:** the card is one element. Label: "<title>, <artist>, song, Apple Music".
  Default activation opens the post, as every card. Custom actions in order: the state's action
  ("Play Preview" in Idle, Paused, Ended and Failed; "Stop Preview" in Loading; "Pause Preview"
  in Playing and Buffering), "Listen on Apple Music", then the card's own (Copy Link, Reply,
  React). Value: "Loading", "<n> seconds left", "Buffering, <n> seconds left", "Paused, <n> seconds
  left", or the Failed line;
  computed when read, never announced every second. A failure of a tap the user made is
  announced once (`UIAccessibility.post(.announcement)`) if the card is on screen. Magic Tap
  pauses or resumes the native preview that is playing or paused in the visible conversation.
- **Spotify, before the widget:** the same, with "Spotify" and "Open on Spotify".
- **Spotify, widget shown:** the player area exposes the widget's own accessibility tree
  (WebKit exposes it); the native bottom row is one element, "Spotify", with the card's actions
  (Close Preview, Open on Spotify, Copy Link, Reply, React). VoiceOver focus moves into the widget
  when it fades in only if VoiceOver focus is still on that card. At release (Close Preview
  included), focus returns to the card, again one element, only if it was inside the released
  widget or on its bottom row and the card is on screen; otherwise it stays where the user put
  it. Magic Tap does nothing for a widget.

### Sizes on every screen (`docs/device-matrix.md`)

| Row | Conversation (pt) | Card (pt) | Art | Spotify in place |
|---|---|---|---|---|
| `se`, `mini` | 375 | 267.5 | 64 | no: under 280, post frame |
| `17` | 402 | 288.6 | 64 | yes |
| `air` | 420 | 302.6 | 64 | yes |
| `max` | 440 | 318.2 | 64 | yes |
| `duo-outer` | 466 | 320 | 64 | yes |
| `duo-inner` side pane | 250 (`sidePaneMinimumWidth`) to its widest | 170 to 320 | 48 under 240 | at ≥ 280 only |
| iPad, `ipad-pro-third`, `ipad-stage-small` | per window | up to 320 | 64 | by width |
| `17-xxxl`, `se-ax3` | — | — | stacked | no |

### Strings (new; added to `messages-placement.md`'s inventory)

| String | Where | Why it earns its place |
|---|---|---|
| Attribution line (placeholder "Preview courtesy of Apple Music") | Apple Music card | Required by Apple's terms; wording set by the lawyer's read |
| "No preview available." | Failed | Names the cause; Play retries |
| "Preview couldn't play." | Failed | The same |
| "Play Preview", "Pause Preview", "Stop Preview" | VoiceOver actions | The button's name per state |
| "Listen on Apple Music" | menu, VoiceOver | Apple's badge wording |
| "<n> seconds left", "Buffering, <n> seconds left", "Paused, <n> seconds left", "Loading" | VoiceOver value | The ring, spoken |

"You're offline.", "Open on <platform>" exist. Nothing announces or explains previews.

### Signposts and budgets

| Signpost (`PerfSignposts`) | Kind | Budget (`perf/budgets.json`) |
|---|---|---|
| `messages.preview.feedback` | interval: Play's touch-up to the glyph's first changed frame (CA commit) | one frame; checked in UI tests |
| `messages.preview.play` | interval: Play's touch-up to Playing (the player's time first past 0, a proxy for first sound) | `previewAudibleMs`: median of 10 plays ≤ 800 on the Duo over Wi-Fi; LTE logged, not gated |
| `messages.inlineEmbed.shown` | interval: Play to the widget's crossfade start | `inlineEmbedShownMs`: median of 10 ≤ 1,500 on Wi-Fi |
| `messages.preview.pause`, `.resume`, `.stop` (reason), `.failed` (cause) | event | — |

- **Scrolling:** the perf gate's existing hitch metric over the 1,000-message conversation, five
  runs each with a native preview playing and with a live widget on screen, against five runs
  with neither: the hitch-time ratio stays within the existing budget, with no new hitch over
  the gate's threshold.
- **Memory:** app footprint while a native preview plays stays within 10 MB of the same
  conversation idle (median of 3). The widget's WebContent process is measured as the "Embeds and
  memory" proof does, from the Mac.
- **Launch, conversation open:** unchanged; no player object exists before the first Play.

## 6. Changes to the plan and specs

One line each; the lead applies them when merging.

- **Plan §4 "The card":** "An Apple Music song plays its 30-second preview on the card in Plain's
  player; a Spotify song plays in Spotify's own compact player swapped into the card; both only
  after the lawyer's read. Other music and every video open the post
  (`messages-rich-previews.md`)."
- **Plan §4 "No preloading":** add "Play on a music card counts as opening the post."
- **Plan §6 "Real taps only":** "Plain never presses play itself; after the user's own tap it may
  start playback through a platform's documented player API (YouTube's IFrame API, Spotify's
  iFrame API)."
- **Plan §6 step 3:** add "Apple Music items: the keyless iTunes Lookup API by id; never Apple's
  pages (App Review 4.5.1)."
- **Plan §6 table, the Spotify, Apple Music, SoundCloud row:** replace "logged-out playback is
  previews (unverified)" with "Spotify: its widget only (Developer Policy V.2.2 forbids preview
  clips in messaging; no `preview_url` for new apps). Apple Music songs: Plain's player, preview
  found by Lookup at Play. SoundCloud: widget in the post frame."
- **Plan §8 Performance:** add `previewAudibleMs` and `inlineEmbedShownMs`; **§8 Signposts:**
  the preview and inline-embed signposts.
- **Plan §9:** add "Playing a song's preview asks that music service for it at the tap: Apple
  Music without cookies; Spotify's player in an empty store of its own, erased afterwards, that
  never receives the browser's cookies or logins."
- **Plan §10, lawyer's read:** add "which Apple license covers in-app song previews (the Search
  API's promotional terms or the Apple Music Feed API's) and its badge and attribution; whether
  Spotify's Widget, in the post frame and in a card, is allowed in a messaging product."
- **Plan §12 phase 1:** music cards open the post, and Spotify items open `open.spotify.com`
  (no widget anywhere) until the read; the players switch on after it.
- **Plan §6 table, Spotify row:** "tier A only once `spotifyWidgetCleared`; until then tier B
  (full site)".
- **Plan §14:** add "Music previews on the Duo" (§7).
- **`docs/messages-protocol.md` §9 `card`:** no new member. Add: "For a music card `title` is the
  track and `author` the artist; whether a card plays a preview comes from the recipient's
  recognizer, never from the body."
- **`docs/messages-api.md`, `docs/messages-storage.md`:** no change. Player state is in memory
  only.
- **`docs/state-rules.md`:** the Messages control table gains the player button (per state, §5)
  and the attribution control, each with its signpost.
- **`FixedChoices`:** `musicPreviewHosts`, `musicLookupLimit`, `inlineMusicEmbedMinWidth` (280),
  `previewPauseRelease` (10 s), `previewOffscreenGrace` (1 s), `previewStallTimeout` (10 s),
  `previewSpinnerDelay` (0.4 s), each with its reason from this document.
- **`docs/research/haptics.md`, `haptics-checklist.md`:** the `failed` row of §4.
- **`docs/privacy.md`:** the sentence of §3 when Messages ships.

## 7. Tests and proofs

### `swift test` (pure, no network)

- Recognizer: Apple Music songs (`/album/…?i=`, `/song/…`), storefronts, extra and duplicate
  query items, non-digit and over-long ids, lookalike hosts (`music.apple.com.evil`,
  `xn--` forms, user info, ports); Spotify tracks with and without `/intl-xx/`, bad ids,
  episodes, albums, playlists, shows; YouTube Music to the YouTube id.
- Lookup parser fixtures: a match with `previewUrl`; no preview; another `trackId`; another
  `kind`; `http`; a host outside `musicPreviewHosts`; user info or port; empty results; malformed
  or over-64-KiB JSON.
- Loader with a scripted session: a redirect inside the hosts (allowed), outside them, to
  `http`, a fourth redirect, over 4 MiB, a 10-s stall, cancellation mid-stream.
- `PreviewPlayer` with a scripted player, clock, session actor and pool: every row of §4's
  tables, both handoffs, two Plays on two cards, a stale generation's result dropped, Pause
  during Loading, the pause release blocked by an audible web view, the off-screen grace.
- Layout rule: art size, stacked, Spotify eligibility by width and text size.

### UI tests (`-PlainTestMessages`, a scripted preview source, silent output)

- Every state of §5, music and video cards, on `se`, `17`, `max`, `duo-outer`, `duo-inner`
  (side pane at 250 and at its widest), `se-land`, `17-land`, `ipad-pro-third`, `17-xxxl`,
  `se-ax3`, `17` at AX5, `17-dark`, `17-contrast`, `17-dark-contrast`, `17-motion`, and Arabic
  runs on `17` and `17-xxxl` (`-AppleLanguages (ar)`) for right-to-left; with long titles,
  missing art and artist, and bright and missing video pictures. Display Zoom on a mini by hand
  (attribution wrap, Failed in and out, Spotify eligibility), as plan §14's places-row proof
  does. Read by the lead.
- Two cards whose messages share a client id from different senders; a cell reused during the
  off-screen grace; a late Lookup after an unsend (dropped).
- A resize across 280 pt with a scripted live widget: released to Idle, scroll anchor kept.
- VoiceOver labels, values, actions per state; the focus move into and out of a widget; Magic
  Tap.
- Scroll away while playing: Stop after the grace; back: Idle.

### Simulator

The proofs' conversation (`ProofConversationViewController`) gains an Apple Music and a Spotify
card, used only in Debug for this proof: a real Lookup and stream and the real widget on the
Mac's network; records both intervals and whether `play()` started the widget.

### On the Duo (lead's runs; proof "Music previews on the Duo")

Pass when all hold:

1. Apple Music: Play to Playing median of 10 ≤ 800 ms on Wi-Fi, Silent switch on, audible; LTE
   logged.
2. With the Music app playing: the preview stops it. After the preview ends, Plain's
   deactivation notified others (logged). Whether the Music app resumes is recorded, not gated.
3. Spotify widget, fresh store, signed out: a 30-second preview plays with no login or app
   prompt; whether `play()` starts it decides one tap or two.
4. A widget or a tab's video starting pauses a native preview; a native preview starting pauses
   the widget and the tab.
5. AirPods removed: paused. A call: paused, not resumed. Lock: stopped. Fold with the card still
   on screen: playing.
6. The hitch and memory conditions of §5.
7. Network trace (Instruments, HTTP traffic): zero requests to Apple or Spotify before the
   first Play while scrolling every card; after a Stop or Release, no new request starts once
   teardown has completed (requests already in flight may finish).
8. The widget's real layout on `17` in right-to-left: Spotify's play button and Plain's line up
   for the two-tap mode, or the two-tap mode moves Plain's button to match.
9. Native and page audio racing: a tab's video started after a preview's Stop, 20 times at
   gaps from 0 to 200 ms: once the handoff is observed, no session call from the retired epoch
   follows (gated); whether the page kept playing at each gap is recorded, not gated (the
   accepted limit of §4).

## 8. Things we will not do

- Extract, record or cache any platform's audio or video.
- Use YouTube storyboards, animated thumbnails, Spotify Canvas or any undocumented asset.
- Read Apple's web pages for card data.
- Play a Spotify link with another service's preview, or ask a matching service.
- Preload a preview, a Lookup or a widget before Play.
- Keep playing in the background or on the lock screen.
- Add a setting for previews, autoplay, or silent-mode playback.

## Open questions for the owner

1. **A tapped preview pauses the user's own music** (Apple's Messages does the same). The
   alternative, mixing over their music, makes both unlistenable. Recorded because the intro's
   rule reads "never interrupt the user's audio".

## Sources

All read 2026-12-05.

- Spotify Developer Policy (effective 15 May 2025): https://developer.spotify.com/policy
- Spotify Widget terms: https://developer.spotify.com/documentation/embeds/terms
- Spotify Web API changes, 27 November 2024: https://developer.spotify.com/blog/2024-11-27-changes-to-the-web-api
- Spotify embeds, sizes: https://developer.spotify.com/documentation/embeds/guides/creating-an-embed/
- Spotify oEmbed: https://developer.spotify.com/documentation/embeds/reference/oembed
- Spotify iFrame API: https://developer.spotify.com/documentation/embeds/references/iframe-api
- iTunes Search API and its promotional content terms: https://performance-partners.apple.com/search-api
- Apple Developer Program License Agreement, 3.3.6(D) MusicKit and 3.3.6(F) Apple Music Feed API:
  https://developer.apple.com/support/terms/apple-developer-program-license-agreement
- App Review Guidelines 4.5.1, 4.5.2, 5.2.3, 5.2.5: https://developer.apple.com/app-store/review/guidelines/
- Apple Music Identity Guidelines: https://marketing.services.apple/apple-music-identity-guidelines
- HIG, Playing audio: https://developer.apple.com/design/human-interface-guidelines/playing-audio
- AVAudioSession `.playback`: https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playback
- YouTube Required Minimum Functionality: https://developers.google.com/youtube/terms/required-minimum-functionality
- YouTube API Services Developer Policies: https://developers.google.com/youtube/terms/developer-policies
- TikTok embeds: https://developers.tiktok.com/doc/embed-videos/
- SoundCloud API terms (effective 30 March 2024): https://developers.soundcloud.com/docs/api/terms-of-use

## Review history

| Round | Date | Blocking (adversarial, UX) | Polish | What changed |
|---|---|---|---|---|
| 1 | 2026-12-05 | 8, 7 | 3, 2 | Apple's two preview licenses told apart (Search API terms vs Apple Music Feed); both players gated on the lawyer's read, not in the alpha before it; no Apple page read (4.5.1); Spotify's Widget question marked unresolved and shared with the post frame. A fresh non-persistent store per widget play, discarded at release; requests built from validated ids; Lookup without redirects; the preview streamed through Plain's own loader with host checks on every redirect and size and time limits. Audio: a session actor off the main thread, play generations, deactivation only when no web view is audible, no category restore, explicit handoffs with the pool. Widgets destroyed, never pooled, released when a post opens on any screen or eligibility is lost. Layout: 64-pt art, no album, full-width bottom row, stacked from XXXL, Spotify eligibility by width and height. States: cancellable Loading (`stop.fill`), Buffering, Failed with Retry and three causes, attribution kept. VoiceOver per state and the widget's own tree. Video glyph and length on dark backings. Reduce Motion static arc. Haptic limits. Episodes deferred. Proof criteria made measurable; YouTube inline called a product choice |
| 2 | 2026-12-05 | 6, 2 | 2, 3 | One Spotify gate for the widget everywhere (inline, post frame, restored tabs); until cleared every Spotify item opens its own site. Session authority as an epoch checked and acted on inside the actor, revoked on handoff; the pause deadline cancelled by Resume, reactivation on Resume; WebKit pause completions awaited before activation; the residual cross-process race an accepted limit with a device test. Atomic pool reservation for the widget with a fixed eviction. Plays keyed by conversation, sender and client id plus a token; cells detach on reuse; terminal states cancel work. Privacy sentence honest about Spotify's temporary storage and third parties. Spotify card keeps a native bottom row (actions, Close Preview) beside the unmodified widget; attribution wraps onto its own row; Failed line symmetric with a fixed button anchor; VoiceOver focus moves only when it still belongs to the card. Playlists get the URL-only card; network proof counts requests before Play and after teardown; more matrix captures |
| 3 (last) | 2026-12-05 | 1, 1 | 2, 2 | Ending an epoch split into finish (deactivates when allowed and retires, atomically; covers Stop and Failed) and handoff (retires only); the race proof gates on no stale session call and records the page's outcome; the plan §9 sentence carries the qualified Spotify wording; VoiceOver focus checks the card (Play is an action, not an element) and covers Close Preview; "Buffering" spoken; Display Zoom by hand. **These round 3 fixes were not reviewed again** (the round limit); the code review of the player checks them |

**Owner decision (2026-12-05):** a tapped preview pauses the user's own music and resumes it when the preview ends, the way Apple's Messages does. This differs from the intro's never-interrupt rule because the user started the preview on purpose.
