# Viewing a shared post: the post viewer

Status: built, 2026-12-07, branch `post-viewer` (from `post-previews`). Companion to
`docs/research/post-previews.md` (how a card is made) and `docs/research/messages.md` §4 and §6
(the post frame). Decisions: `docs/decisions.md`, "The post viewer". Controls by state:
`docs/state-rules.md`, "The post viewer".

Owner (2026-12-07), in order:

1. "the way we show them should also be improved I should be able to watch the media on the
   browser tab".
2. "actually the media should open in a sort of web view that gives me the option to make it
   into a tab in the browser. this will prevent users from having a bunch of open tabs etc. make
   it performant maybe even caching things properly if you think is worth it and it can be done
   elegantly".

## Post View (2026-12-08, branch `post-view`)

Owner (2026-12-08), correcting an earlier direction: "if a link opens to an app go to the app,
don't disrupt that intended iOS feature. I just wanted when we do stay on our app for it to show
properly and allow me to play it and watch them, so I can send it to my friends that don't have
the social media app. Do allow users to see the actual website by showing our view as an obvious
sort of read mode that we provide, but have an obvious way to close it and go to the actual
page." Decisions: `docs/decisions.md`, "Post View". Controls: `docs/state-rules.md`, "Post View".

### Bottom line

- **Apps first, untouched.** A card's tap asks iOS (`universalLinksOnly`); a tapped page link is
  WebKit's as before. Post View only ever replaces a page whose answer already came back to
  Plain, so it never stands in an app's way.
- **Post View = the post frame, everywhere a post stays in Plain:** the chat viewer (after the
  app check) and, new, any tab that goes to an Instagram, TikTok, X or YouTube post from outside
  that platform's site. The platform's official embed, Plain's header, **Show Website** always
  on screen, "Post View" in the pill.
- **Leaving is one crossfade:** Show Website holds Post View's picture until the real page has
  drawn; Back over a page shows that page; a post the platform refuses becomes its real page by
  itself.
- **A tap on the post inside the embed stays** (the Instagram "See this post in the app" wall
  the test iPhone hit): Show Website pulses instead.
- **YouTube now plays in its privacy-enhanced embed**, not its mobile page.
- **Added the same day** (branch `post-view-2`): Reddit, Threads, Facebook videos and Spotify;
  see "Post View, more sites". Apple Music stays its page.

### Embeds, checked 2026-12-08

From the platforms' docs and live fetches with an iPhone Safari user agent and Referer
`https://plainbrowser.com/` (no cookies). "Plays" is from the simulator and phone passes below.

| Platform | Official embed | Login wall | Media | Leaks (beyond the platform) | Terms |
|---|---|---|---|---|---|
| Instagram post, reel | `instagram.com/{p,reel}/<code>/embed/captioned/` ([docs](https://developers.facebook.com/docs/instagram-platform/oembed)) | None for public posts; private, age-restricted, Stories and embed-off posts refuse | Reel plays inline after a tap, with sound; a carousel swipes inside the embed | Meta logging, Instagram CDN | A front-end view of the post only |
| TikTok | `tiktok.com/player/v1/<id>` ([docs](https://developers.tiktok.com/doc/embed-player/)) | None | Tap to play with sound, full screen button, captions on by default | Heavy: TikTok's privacy framework, webmssdk, slardar, tea | Developer ToS |
| YouTube video, Short, live | `youtube-nocookie.com/embed/<id>?playsinline=1&enablejsapi=1&origin=...` ([API](https://developers.google.com/youtube/iframe_api_reference)) | None; age-restricted videos refuse | Inline, tap to play with sound, full screen, captions | Google ads and logging (non-personalized on the nocookie host, [Google](https://support.google.com/youtube/answer/171780)) | Needs a Referer (Plain's host page); no overlay on the player ([RMF](https://developers.google.com/youtube/terms/required-minimum-functionality)) |
| X | `platform.twitter.com/embed/Tweet.html?id=<id>&dnt=true` (undocumented; what widgets.js makes) | None for public posts | Video inline | `cdn.syndication.twimg.com`, `syndication.x.com`, `pbs.twimg.com` | Keep content intact ([display](https://docs.x.com/developer-terms/display-requirements)) |
| Reddit | `embed.reddit.com/r/<sub>/comments/<id>/...` | None with a phone user agent; a bot check is the risk | Native media | Not measured | Not fetched |
| Threads | `threads.com/@<user>/post/<code>/embed` | None | Not tested | Meta logging | Meta Platform Terms |
| Facebook | `facebook.com/plugins/{post,video}.php?href=...` | None for public posts; people's posts mostly refuse | Video plugin plays with sound | Heavy Meta logging | Meta Platform Terms |
| Spotify | `open.spotify.com/embed/<kind>/<id>` | 30 s previews signed out | Tap to play | Spotify CDNs | Do not modify the iframe |
| Apple Music | `embed.music.apple.com/...` | 30 s previews signed out | Tap to play | Per-domain identifier | — |

**Plain's own player over a media file (og:video): no.** Instagram's `video_url` and Meta's
`fbcdn` files are signed and expire in days; TikTok's need signed links and cookies; YouTube's
terms bar direct play; X's MP4s work but using them outside X for Websites conflicts with its
terms; Reddit's HLS works but is the only one. Post View shows the platform's own embed.

### When Post View applies in a tab

| The tab goes to a post | Post View? | Why |
|---|---|---|
| A link from another app, a chat link, a typed or pasted address | Yes | The person landed on a shared post; the site's own page walls a signed-out visitor |
| A tapped link on another site, a share link (`t.co`, `vm.tiktok.com`) that redirects to a post | Yes, when no app took it | WebKit offered it to the app first |
| A tap inside the platform's own site | No | The user is using the site (probably signed in) |
| Back, Forward, Reload, a form, a restore | No | The user returns to what they saw |
| The same post after Show Website, in that tab | No | The user chose the page |
| The platform's answer is another site | No | That site's page |

An offer in the pill, as Reader's, was the other candidate. It would leave the owner's friend
(no app, first visit) under the sign-in wall with one more thing to find; automatic with Show
Website always on screen is the calm version of the same thing.

### How it is built

- **Decided at the answer.** `TabWebViewHandler` notes a main-frame navigation's first post
  address (`WebViewPool.notePostViewAction`; a redirect hop keeps it, so Instagram's own
  redirect to its sign-in page is still the post), and at `decidePolicyFor response`
  (`postViewAnswer`, `PostViewRules.post`) cancels the page and shows the frame
  (`showPostView`). The cancel ends the navigation with WebKit's silent "interrupted" error; the
  page the link was on stays in the web view under Post View.
- **Back over that page** (`Tab.goBack` → `leavePostView`) drops the frame and crossfades to the
  page, which never left. **Show Website** (`Tab.showWebsite` → `showWebsite`) loads the post's
  page through the normal navigation, remembers the post for the tab, and keeps a picture of Post
  View over the page until it has committed and reached 60 % of its load (at most 3 s).
- **Fallback.** `PostFrame` hands an unavailable post to `showWebsite(why: .unavailable)`.
- **Same post.** `PostFrame.leave(to:)` checks `PostViewRules.isSamePost` before leaving.
- **Card.** `messagesOpenPost` awaits `AppLinkCenter.check(source: "card")`, then opens the
  viewer.

### Live pass, 2026-12-08

Test iPhone 14 Pro, Plain Dev, real posts, card tap in a chat (`PostViewerCaptureTests
.testCapture5Platforms`). "Ready" is tap to playable (frame) or tap to the page drawn.

| Card | Shows | Ready (ms) | Notes |
|---|---|---|---|
| Instagram post | Post View | 1008 | |
| Instagram reel | Post View | 1358 | |
| YouTube video | Post View (nocookie) | 821 | |
| YouTube Short | Post View (nocookie) | 726 | |
| TikTok | Post View | 736 | |
| X | Post View | 778 | |
| Reddit | page | 1601 | no frame (Codable platform set) |
| Facebook | page | 890 | no frame |
| Threads | page | 1139 | no frame |
| Spotify | page | 713 | no frame |
| Apple Music | the Music app | n/a | universal link: iOS opened the app, as intended |
| Article | page | 979 | |

## Post View, more sites (2026-12-08, branch `post-view-2`)

Reddit, Facebook (videos and reels), Threads and Spotify show in Post View, with the first four's
rules (apps first; decided at the answer; Show Website and Back always there). Decisions:
`docs/decisions.md`, "Post View, more sites".

| Site | Recognized address | Embed | Shows when | Falls back by itself when |
|---|---|---|---|---|
| Reddit | `/r/<community>/comments/<id>` (www, old, new, m) | `embed.reddit.com/r/<community>/comments/<id>/?embed=true&showmedia=true` | its `resize.embed` height message | no height 3 s after its frame loads ("Not supported post", "Page not found") |
| Threads | `/@<user>/post/<code>` (threads.com, threads.net) | `www.threads.com/@<user>/post/<code>/embed/` | its height, a bare number from `www.threads.com`, and its document has a post body | no height 3 s after its frame loads, or its document is the `ErrorText` refusal |
| Facebook | `/reel/<id>`, `/watch?v=<id>`, `/video.php?v=<id>`, `/<page>/videos/[<slug>/]<id>` | `www.facebook.com/plugins/video.php?href=<video>&show_text=false` | its frame loads and its document names the video | its document is the "Video Unavailable" refusal (the embed's own signs are the same as for a video it shows) |
| Spotify | `[/intl-xx]/{track,album,playlist,episode}/<22-char id>` | `open.spotify.com/embed/<kind>/<id>` | its frame loads | no answer in 15 s |

Not in Post View, as pages: Reddit's `/comments/<id>`, `redd.it` and `/r/<x>/s/<code>` share
links until they redirect to an address with the community (they always do); Facebook posts,
pages and `/share/` links until they redirect to a video; Threads profiles; Spotify artists and
shows; Apple Music (the Music app takes its links).

Checked with plain fetches (iPhone Safari user agent, Referer `https://plainbrowser.com/`, no
cookies): Reddit's embed needs the right community ("Not supported post" with a wrong one,
"Page not found" without one); Threads' embed shows a public post with its video signed out and
"Thread not available" for one it will not show; Facebook's video embed plays a public Page's
video signed out, answers others with "Video Unavailable", and sends the same `type=resize`
message to Plain's page in both cases; Spotify's embed shows the track with its preview.
The documents tell the refusals apart (2026-12-08, the same fetches, English and Spanish):
Facebook's playable video is 64 KB with `videoID` and an `.mp4`, its refusal 41 KB with the
`_496d` "Video Unavailable"/"Video no disponible" block and neither; Threads' post has a
`BodyTextContainer`, its refusal an `ErrorText` "Thread not available"/"El hilo no está
disponible" block and no body. Both answer 200.

## Bottom line (the post viewer, 2026-12-07)

Since 2026-12-26 the viewer shows posts only; a card with any other link opens a new tab
(`docs/decisions.md`, "A chat's link opens one new tab").

- **A card's tap opens the post in a viewer over the chat.** No tab is made. Close, or a swipe
  down, puts it back in its card.
- **"Open as Tab" makes the same page a tab, with no reload.** A playing video keeps playing.
- **Instagram, TikTok and X play in the platform's official embed** (the post frame, unchanged);
  YouTube plays on its own mobile page; every other link is the page itself.
- **The page of the last closed post stays warm for a minute.** The same card again shows at
  once. No media cache of our own.
- **Nothing loads before the tap.**
- **Nothing reaches History until "Open as Tab".**

## 1. What happened after the tap before this lane

`BrowserViewController.messagesOpenPost` made a new tab for every card (`session.tabs.newTab`),
zoomed it out of the card and kept a typed way back (`MessagesOpener`): Back on the tab's first
page zoomed it into the card again and closed the tab. Three things followed from that:

- A post looked at and left any other way than Back (the switcher, another tab, the app left)
  stayed as a tab. Ten posts looked at were ten tabs.
- Every post looked at was a History entry, an iCloud tab and a card in the switcher.
- Beside the side pane (the Duo's inner screen) there was no way back at all: each card was a
  new tab in the page area.

What played was already right for the three platforms with a wall: their cards opened Plain's
post frame (the official embed), and YouTube its own page. So the viewer keeps the content and
changes the container.

## 2. The design

### The viewer's page is a tab in no list

The pool owns every web view, and the post frame is state on a `Tab` (`Tab.postFrame`). So the
viewer's page is a `Tab` the pool makes (`WebViewPool.makeTab`) and the `TabStore` never lists
(`EngineTabs.makeDetachedTab`). Everything a page needs (the pre-warmed web view, content rules,
the post frame and its fallback, dialogs, crash recovery) works because it is a tab; everything
a listed tab gets (a switcher card, a row, saved state, iCloud, History) does not happen because
the store and the shell's `show(_:)` never see it.

"Open as Tab" is then two existing steps: the store learns the id (`adoptDetached`, the path a
popup's tab takes), and `show(tab)` attaches it to the page's place. `WebViewPool.attach`
re-parents an attached tab's web view (and its post frame's surface) without a reload: it is the
same call that moves a tab between the Duo's panes.

Rejected:

| Idea | Why not |
|---|---|
| A `TabStore` entry marked hidden | Every list, count, neighbour, sync and restore path would have to skip it; one miss shows a ghost tab |
| A web view outside the pool (`SFSafariViewController`, a plain `WKWebView`) | The pool owns every web view (AGENTS.md); Safari's view cannot become a tab; a second `WKWebView` would reload on promotion |
| Keep post tabs and close them harder | Still a tab while it shows: the bar, the switcher card, History; and the owner asked for the opposite default |

### Motion

Over Messages' full-screen surface the viewer grows out of the card's picture with the zoom post
tabs already used (`TabGalleryTransition`, `Motion.galleryZoomSpring`; a fade under Reduce
Motion or when the card is not on screen), and closes with the same zoom reversed. A swipe down
on the header drives that zoom under the finger and commits by the opener swipe's rule
(`FixedChoices.postViewerSwipeCommit`, `postViewerSwipeFlickSpeed`). The card's picture stands
in for the page until it has something to show.

Beside the side pane the viewer fades into the page area (`Motion.crossfadeDuration`): there is
no card under it to zoom from, and ui-motion §4.2 gives a change of content in place a fade.

"Open as Tab" crossfades a picture of the viewer off the tab (0.2 s) while the bar returns: the
page stays where it is, the header gives way to the bar.

### Performance and caching

| Question | Answer | Why |
|---|---|---|
| Pre-warmed web view | Yes: the pool's (`warmUp`), as for any tab | Already there |
| Load on touch-down | No | About 100 ms sooner, and it fires on every scroll that starts on a card. The load already runs under the 0.3 s zoom |
| Pre-load the first visible card | No (`postViewerLoadsBeforeTap = false`) | It tells the platform what the user's friends sent before the user chose to look; and each embed is a 60 to 150 MB process |
| Keep the last page warm | Yes, 60 s (`postViewerWarmSeconds`), paused, one page | "Close, read the reply, look again" is instant; a minute bounds the memory |
| A media cache of our own | No | WebKit's HTTP cache serves a second load of the same post already; storing the platforms' video is against YouTube III.E.1 and App Review 5.2.3 |
| Memory | One page on screen, one warm; the warm one goes on a memory warning, on another card's tap, at the minute's end | The cap of two live embeds (`postFrameMaxLiveEmbeds`) covers both |

### Placement, History, private mode

See `docs/decisions.md`, "The post viewer".

## 3. Per platform

"Before" is `dev` at 9f38e298 (a new tab for every card). "After" is this branch (the viewer).
Captures: section 5. "Signed out" means the embed's and the page's own cookie jar: the embed's
store is not persistent and holds nothing of the user's; a page in the viewer uses the profile's
store, as a tab does, so a user signed in to a site in Plain is signed in there too.

| Platform | Before (a new tab) | After (the viewer) | Plays signed out? | Seen on the simulator (iPhone 17, 2026-12-07) |
|---|---|---|---|---|
| Instagram post | Post frame in a tab: Instagram's embed | The same post frame, in the viewer | Photo: yes. A carousel: the embed shows the first picture and its own arrows | The picture, caption and likes show. A tap on the picture is the embed's own link to instagram.com, which then shows "See this post in the app" (Instagram's wall); Back in the header returns to the post |
| Instagram reel | Post frame in a tab | The same, in the viewer | Yes, in the embed, after the user's tap, with sound | Plays after one tap; keeps playing through "Open as Tab" |
| Instagram story, profile | A tab on instagram.com | The page, in the viewer | No: instagram.com asks to sign in for a story; a profile shows a few posts, then the wall | Not captured (no stable public story) |
| TikTok | Post frame in a tab: TikTok's player (`/player/v1/<id>`) | The same, in the viewer | Yes, in TikTok's player, after the user's tap | The player and its poster show with TikTok's own play glyph. The simulator's tap did not start it (the frame after the tap is the same); on the Duo the same player started on the tap (`docs/decisions.md`, 2026-12-05). To confirm on the test iPhone |
| YouTube video | A tab on m.youtube.com | The same page, in the viewer | Yes: YouTube's own page plays, muted first, with its "Open App" button | Played by itself, muted; kept playing through "Open as Tab" |
| YouTube Short | A tab on m.youtube.com | The same page | Yes | m.youtube.com turned the Short's address into its watch page and played it |
| X | Post frame in a tab: X's `Tweet.html` embed | The same, in the viewer | Text and pictures: yes. Video: X's embed plays it in place | The post, its picture and counts show |
| Reddit | A tab on reddit.com | The page, in the viewer | Text and pictures: yes. Video: Reddit's own player on the page. Reddit sometimes serves a bot check to a signed-out phone (seen with curl from the owner's network, not in this run) | The thread shows, under Reddit's "Sign in with Google" sheet, which closes |
| Facebook | A tab on facebook.com | The page, in the viewer | A public Page: yes, with "Log in" and "Open app" banners. A post or reel of a person: mostly the login wall | The Page shows. Facebook's page asked to open its app at once: Plain's "Open this link in another app?" came up over the viewer (the app-links lane's to settle) |
| Threads | A tab on threads.com | The page, in the viewer | A public profile or post: readable for a moment, then Threads' "Log in" sheet covers it | As described; the same "Open this link in another app?" first |
| Spotify | A tab on open.spotify.com | The page, in the viewer | No full track: "Sign in to see lyrics and listen to the full track". Spotify's page may play a short preview for some tracks | The track's page shows, with its Play button and the sign-in card |
| Apple Music | A tab on music.apple.com | The page, in the viewer | A 30 to 90 second preview: yes ("Preview"). The full song needs an Apple Music subscription and sign-in | The song's page with Preview shows |
| Any article | A tab | The page, in the viewer | Yes | Loads as in a tab |

Not changed here: which platforms use the post frame (`FixedChoices.postFramePlatforms`). Reddit,
Facebook and Threads have official embeds too (Reddit's `embed.reddit.com`, Facebook's
`plugins/post.php` and `plugins/video.php`, Threads' `threads.net/.../embed`); moving them into
the post frame would spare the user their sign-in sheets and app prompts for a public post. Each
needs `SocialLink` to recognize its post addresses and an `EmbedHostPage` template checked on the
device, as the first three were: a follow-up, listed in "Left to do".

## 4. What cannot play without the user's login

- **Instagram:** private accounts, stories, age-gated posts, and anything past the first post of a
  profile. The embed shows the fallback ("Instagram can't show this post here.") with the way to
  the full site, where Instagram asks to sign in. Following the embed's own links (the picture,
  "View more on Instagram") lands on instagram.com's "See this post in the app" wall.
- **TikTok:** private videos, videos whose owner turned embedding off, and age-restricted ones:
  the player says so, and the fallback takes its place.
- **X:** posts of protected accounts, deleted posts, and "sensitive" media (the embed hides it
  behind X's own notice, which needs a signed-in X to lift).
- **YouTube:** age-restricted and members-only videos, and private ones: YouTube's page asks to
  sign in.
- **Reddit:** NSFW and quarantined communities, and private ones.
- **Facebook:** most posts and reels of people (not Pages), groups, and anything not public.
- **Threads:** everything after the first moments: the "Log in" sheet returns on scroll.
- **Spotify:** full tracks and podcasts. **Apple Music:** full songs.

In all of these the viewer shows the platform's own sign-in page. A user who signs in there is
signed in for that site in Plain (the viewer's page uses the profile's website data, as a tab
does); the post frame's embeds never are (their store keeps nothing).

## 5. Proof

- **Unit tests:** `PostViewerTests` (BrowserCoreTests): what opens, the warm page's minute, one
  page shown and one warm, the swipe's commit, placement.
- **UI test and captures:** `PostViewerCaptureTests` (PlainUITests/Features/Messages; needs the
  network, runs on request with `PLAIN_CAPTURE=1`), iPhone 17 simulator, 2026-12-07, after the
  merge of `dev` at c61c2a06, 5 of 5 passed:
  - the reel strip: card, zoom, open, playing, "Open as Tab", still playing as a tab. The test
    reads `postViewer.promoted` = "same": the page's navigation count did not change, so the same
    web view moved and nothing loaded again;
  - the close strip: open, Close, the card again, the same card reopened warm, a swipe down;
  - YouTube's page: open, playing, "Open as Tab";
  - the menu (Share, Copy Link);
  - one capture per platform of section 3, and one after a tap for Instagram, TikTok and a Short.
- **Tap to ready** (`postViewer.ready`: the tap until the embed shows the post or the page's
  load ended; the same run, one sample each, a simulator on a test Mac that ran other lanes'
  jobs at the time, so read them as an upper bound):

| Post | Ready by | ms |
|---|---|---|
| Instagram post | embed | 3167 |
| The same card again within the minute | warm page | 2 |
| Instagram reel | embed | 4147 |
| TikTok | embed | 3325 |
| X | embed | 3253 |
| YouTube video | page | 5773 |
| YouTube Short | page | 237 |
| Reddit | page | 2242 |
| Facebook | page | 3463 |
| Threads | page | 3045 |
| Spotify | page | 876 |
| Apple Music | page | 2028 |
| An article | page | 213 |

  On the test iPhone (iPhone 14 Pro, Debug build, Wi-Fi, 2026-12-08, one sample each; the
  reel strip and the per-platform pass both passed there, and "Open as Tab" read "same"):
  Instagram post 750 ms, Instagram reel 1176, X 743, TikTok 2447, YouTube Short 1287,
  Reddit 1707, Facebook 2477, Threads 1044, Spotify 770, Apple Music 1241, an article 984.
  The reel played in the viewer after one tap and went on playing as a tab.

  The viewer itself is on screen at once: the card's picture zooms for 0.3 s while the page
  loads under it. The two short times (the Short, the article) are loads that ended before the
  zoom did.

## 6. Left to do

- **TikTok's play by hand:** the UI test's tap does not start TikTok's player, on the simulator
  or on the test iPhone (the frame after the tap is unchanged, 00:00); the player and its
  poster load. On the Duo the same player started on a finger's tap in the post-frame lane's
  device check. One tap by hand on a phone settles it.
- **Reddit, Facebook and Threads in the post frame:** done on 2026-12-08 (branch `post-view-2`), with
  Spotify; see "Post View, more sites".
- **"Open this link in another app?" over the viewer** (Facebook, Threads) and a page an app
  took (`closeTabTakenByApp` ignores a tab in no list): the `app-links-stay` lane's file.
