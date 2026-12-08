# Messages: post previews (the card of a shared link)

Status: audit and build, 2026-12-07, branch `post-previews` (from `dev`). Companion to
`docs/research/messages.md` (§4 the card, §6 how a card is built, §9 privacy),
`docs/research/messages-rich-previews.md` (video and music cards) and
`docs/research/post-viewing.md` (what a tap on a card opens; branch `post-viewer`).

Owner (2026-12-07): "the experience needs to be improved for instagram links I don't even see
the preview in the thread like I was on instagram does. probably needs to be reviewed for other
platforms too".

## Bottom line

- **The card design was already there; the card was not being built on the path the owner
  used.** A link shared from another app (the Share extension) was sent as its address and the
  other app's title, nothing else: no fetch, no picture, no author. That is the "Link" card
  with a URL in his screenshot.
- **Instagram's own share links were not recognized.** `instagram.com/share/reel/…` (what
  Instagram's share sheet gives) is not a post address, so the card had no Instagram mark, and
  its tap opened a plain page, not the post frame.
- **A link pasted and sent at once went as text.** The composer built the card 350 ms after
  the last keystroke; Send before the card's text arrived sent the link with no card.
- **Now:** every path builds the card on the sender's phone with the same builder. A shared
  link's card is built when Plain sends it; a share or short link becomes the post it leads to;
  Send waits up to 1.5 s for a card in progress; what the other app handed over (title,
  picture) fills what the page did not give. Nine more sites get their own mark and name, and
  a card is never a bare "Link".
- **Privacy is unchanged and now tested end to end:** the sender's phone fetches, without
  cookies; the receiver's phone asks Plain's server only.

## 1. What a shared link looked like (before), by path

| Path | Before | Why |
|---|---|---|
| Share extension (another app's share sheet) | The site's mark only when the address was a post Plain recognized; the other app's title as the caption; no author, no picture, no play glyph. An address Plain did not recognize: "Link", the title, nothing else | `MessagesService.importHandoff` made `MessageCard(url:, title:)` from the record and never called the card builder. The extension reads only the URL and the item's title |
| Send in Plain (the page sheet's Send) | The full card (text first, picture after), built while the sheet is open | `SendPageView` calls `model.card(for:)` |
| Pasted or typed link, sent after a moment | The full card | The composer builds it 350 ms after the text settles (`FixedChoices.messagesLinkSettle`) |
| Pasted link, sent at once | Plain text with a tappable link; no card | Send took whatever card was ready; none was |
| Any path, to someone who has not accepted yet | The card's text without its picture | Not this lane's: the owner decided 2026-12-07 that a card in a pending request shows its picture; lane `request-card-picture` changes the server and the pending send path. Nothing here strips or hides a picture |

## 2. Each platform: what can be read, and from where

Measured 2026-12-07 with the builder's own request (an ephemeral session, no cookies, an iPhone
Safari user agent, `Accept-Language: en`), from a home connection. "Head" is the page's `<head>`
(Open Graph). Saved copies of every answer are the tests' fixtures
(`Tests/BrowserCoreTests/Fixtures/PostPreviews`).

| Platform | Source used | What it gives | Before → after |
|---|---|---|---|
| Instagram post `/p/` | Head | Author ("NASA on Instagram: "…""), handle (`twitter:title`), caption, picture (square crop, 640 px) | Card when pasted; bare from the share sheet → full card on every path, handle added |
| Instagram reel `/reel/`, `/reels/`, `/tv/` | Head | The same, picture 9:16; video by its address. No length, no video file | The same; the owner's case |
| Instagram share link `/share/reel/…`, `/share/p/…` | Head; the page's own `og:url` names the post | Everything a reel or post gives | "Link" + URL, opened as a page → the reel's card with the canonical address, opens as a post |
| Instagram profile | Head | Name, handle, "267M Followers…", the profile picture | "Link" with Instagram's title → Instagram mark, name, the line, picture |
| Instagram story `/stories/<user>/` | Head | "Watch this story by … before it disappears.", the profile picture. Never the story itself | "Link" → Instagram mark and that line |
| Instagram private, removed, age-gated | Nothing (the page is Instagram's shell, title "Instagram") | Nothing | "Instagram post" + address, as before; the other app's title and picture now fill it when shared |
| TikTok video | Nothing keyless. The page's head is "TikTok - Make Your Day"; the oEmbed now answers with the player's iframe only (no title, author or thumbnail) | The handle, from the address | Handle and mark → the same, plus the share sheet's title and picture when TikTok hands them over; the slogan is no longer taken for a title |
| TikTok short link `vm.tiktok.com`, `tiktok.com/t/` | The redirect | The video's address | "Link" → the video's card (handle, mark, opens as a post) |
| YouTube video, `youtu.be` | Keyless oEmbed | Title, channel, thumbnail (480×360 with black bars) | 4:3 picture with bars → the middle of it at 16:9 |
| YouTube Short | Keyless oEmbed | The same | 4:3 → 9:16, play glyph |
| X post | The page's head, else keyless oEmbed (`publish.x.com`, `dnt=true`) | Head: name, handle, text, the post's picture with its size. oEmbed: name and text, no picture | Text only → text and picture |
| Reddit post | Keyless oEmbed (`reddit.com/oembed`) | Title, author. The page answers a logged-out phone with a check page ("Reddit"), which is not read | "Link" → Reddit mark, `r/<community>`, the title; no picture |
| Reddit, other pages | Nothing | Nothing | "Link" → "Reddit" + address |
| Facebook page | Head | Title, description, picture | "Link" → Facebook mark, title, picture |
| Facebook video, reel, most posts | Nothing: the address answers with the login page | Nothing; the login page is never read into the card | A card titled "Log into Facebook" → "Facebook" + address, or the share sheet's title and picture |
| Threads profile | Head | Name, handle, bio, picture | "Link" → Threads mark, name |
| Threads post | The two posts tried were sent to Threads' front page ("Threads • Log in"); a post Threads serves logged out is read from its head like a profile | Nothing in this audit | A card titled "Threads • Log in" → "Threads" + address, or the share sheet's title and picture |
| Spotify track, album, playlist | Head | Title, "Artist · Album · Song · 1987", square artwork, length (`music:duration`) | "Link" with the artist line as text → Spotify mark, artist, title, artwork, length |
| Apple Music song, album | Head | "Song by Artist on Apple Music", artwork (1200×630), length (`music:song:duration`) | "Link" → Apple Music mark, artist, title, artwork, length |
| Vimeo | Head | Title, description, picture, video | "Link" → Vimeo mark, play glyph |
| Any other page | Head | `og:title`, `og:description`, `og:image` and its size, `og:site_name`; else `<title>` and `description` | "Link", the description, picture → the site's name, the headline, picture |

### Why Instagram showed nothing

Not because Instagram hides it: a public post's or reel's page gives a logged-out phone its
author, caption and picture in the head (about 130 KB in; the builder reads up to 2 MB and stops
at `</head>`). The causes were ours: the Share extension's path never fetched (§1), and
Instagram's share-sheet address is a `/share/` link Plain did not know as a post.

What stays out of reach without the person's login, and is not worked around: private accounts,
removed and age-gated posts, stories' content, a reel's length and its video file. Instagram's
oEmbed needs an app token, which a browser on the person's phone cannot hold, so it is not used.
Nothing is read behind a login, no bot check is answered, and no crawler's user agent is
claimed.

### The share sheet's own items

The extension now reads every provider of every item: the URL, the item's title
(`attributedTitle`, else `attributedContentText`, else a short plain text beside the link), and
a picture when the app offers one that is not itself the link (`public.image`). The picture is
decoded through ImageIO at a card's size (1,080 px, JPEG) off the main thread and kept beside
the handoff record as `picture.jpg`, never in its JSON. Since the merge with share-send
(2026-12-08) the extension also builds the link's card itself, before it seals: the card's
words go in the record, its picture (the page's, else the sharing app's) in `picture.jpg`, and
the extension uploads that picture and seals the whole card. Plain's import shows the same
card and never builds another for a record that was sealed (decisions, "A shared post is one
card, whoever sends it"). The types each provider offers are
logged by name only (`share item types: …`, Debug level), so what a given app hands over can be
read from the device's log without guessing.

The page's own words and picture win; the sheet's fill a card that has none ("Reel from
menaceracinghq", TikTok's title). What Instagram's and TikTok's apps actually offer besides the
URL could not be measured in the simulator (neither app runs there): the device pass should
share one reel and one TikTok and read the log line.

## 3. Privacy

The rule (plan §6 and §9): the sender's phone builds the card and sends it end-to-end
encrypted, its picture as an encrypted `card_image` attachment. The receiver's phone draws the
card from the message and fetches nothing from the platform to show it.

Checked against the code and by test:

- **Receive.** The engine's only network is `MessagesTransport` to Plain's server and its
  bucket. No code path on receive reads `card.url`. `LivePostPreviewTests` records every host the
  receiving device asks during a real round trip on the dev server: Plain's API and its bucket,
  never Instagram or its CDN.
- **Send.** `CardBuilder` uses an ephemeral `URLSession` with no cookie storage, no cache and
  no credentials: the person's cookies and logins in Plain never go, by construction (the tests'
  stub counts requests with a `Cookie` header: none). Only `https`, port 443, public host names;
  every redirect is checked again, five at most; the page is read up to `</head>`, the picture up
  to 8 MB and decoded through ImageIO only.
- **What the sender's fetch tells the site:** the phone's IP address, the link, an iPhone
  Safari user agent, `Accept-Language: en`. No more than opening the link tells it, and less
  (no cookies, no scripts run, no other requests). It does happen before the person opens the
  link: when a link sits in the composer, and when Plain sends a link shared from another app.
  That was already the rule for a pasted link (plan §6).
- **X:** its page is now asked before its oEmbed. Same company, same link, no cookies; the
  oEmbed keeps `dnt=true`.
- **A page cannot dress as another site.** The mark comes from the address's host
  (`CardSite`, `SocialLink`), never from the page. A share link becomes the post its page names
  only when that page is on the same site.
- **A wall is never read.** A fetch that ends on a sign-in, consent or challenge page, or that
  was sent from a post's address to the site's front page, gives the card nothing
  (`CardRead.isWall`).

## 4. What was built

- **`CardSite`** (BrowserCore): the site of an address by its host, with a name and an SF
  Symbol: Instagram, TikTok, YouTube, X, Reddit, Facebook, Threads, Spotify, Apple Music, Vimeo.
  Generic symbols only; Plain ships no one else's logos.
- **`CardRead`** (BrowserCore, pure): walls, the post a share or short link leads to, names and
  handles from titles, lengths, YouTube's picture shape, Reddit's oEmbed address.
- **`PostCard.apply(openGraph:)`** reads each site's shapes (table above); a known site's bare
  `<title>` is its slogan and is not a title.
- **`CardBuilder`**: where the redirects ended; X from its page first; Reddit from its oEmbed;
  a build can be given a shorter time (`within:`); requests can be answered from saved pages in
  tests.
- **The Share extension's links get a real card.** `MessagesService.importHandoff` builds it
  when Plain sends the record, within `FixedChoices.messagesShareCardWait` (4 s), then fills it
  from the share sheet's title and picture. Offline or slow, the message still goes, with what
  the sheet gave.
- **Send waits for a card in progress, briefly.** `FixedChoices.messagesCardSendWait` (1.5 s):
  the message then goes with what is ready (the whole card, its text, or the link as text). A
  card is never changed after it is sent: the protocol has no card edit, and a card that grew
  later would also mean a fetch after the send.
- **The composer shows the wait:** the card row appears as soon as a link's build starts, with
  the site's mark and name, the address, and a spinner where the picture goes.
- **The card:** the site's mark and name for the ten sites; the caption is two lines
  (`ChatCardLayout.captionLines`); a page's card is headed by the site's own name and shows its
  headline; a song's shows artist, title, artwork and length; a card with nothing read says
  "Instagram reel", "YouTube Short", "Reddit" or the host, never "Link".
- **Unchanged:** the picture's rules (JPEG of at most 1,080 px, an encrypted attachment, a
  32 px stand-in in the message), the card's layout and motion
  (the picture fades into the place the card kept), the wire format.

## 5. Limits

- **Instagram:** private, removed and age-gated posts, and stories, give no card content
  without the person's login. Instagram sometimes answers a logged-out fetch with its login
  page (rate limits by address): the card is then the fallback, filled from the share sheet.
- **TikTok:** no caption or picture without TikTok's app handing them over in the share sheet.
- **Facebook, Threads:** videos, reels and the posts tried need a login; pages and profiles work.
- **Reddit:** title and community, never a picture.
- **Lengths:** only where the page says (songs, Vimeo). Not Instagram, TikTok or YouTube.
- **A shared link's card is built when Plain next runs,** not in the extension: the extension
  never sends (phase 1), so nothing is lost, but the thread shows the message a moment (at most
  4 s) after Plain opens.
- **No loading card in the thread.** The card is finished before the message exists, so the
  thread never shows a card being built; the composer does.

## 6. Tests and proofs

- `PostPreviewTests` (BrowserCore, `swift test`): each platform's saved page into its card;
  walls; a page that claims another site's post; the sites by host.
- `CardBuilderPlatformTests` (Messages): the builder against saved answers: the Instagram share
  link, TikTok's short link, Facebook's login wall, Reddit's oEmbed only, X's page then oEmbed,
  a Short's shape, a slow site and the share's wait; which hosts were asked; no cookies.
- `LivePostPreviewTests` (dev server): the receiver gets the whole card and its picture and
  asks only Plain's hosts.
- `PostPreviewCaptureTests` (`-PlainMessagesDesign previews`): one card per platform, built
  live by the app's builder from public links, on the SE and the iPhone 17, light and dark.

Results, 2026-12-07 (after the merge of `dev` at c61c2a06):

- Package tests: `BrowserCoreTests` and `MessagesTests` pass on a test Mac (717 tests).
- Live round trip (`LivePostPreviewTests`, dev server and its bucket, 2026-12-08): passes. The
  receiver got the card whole with its picture, and its phone asked two hosts only: Plain's
  API and Plain's bucket. Nothing was asked of Instagram or its CDN.
- Captures: all four rows pass, and every capture was read. Each of the 14 live links made its
  card on a simulator: picture, author, two caption lines, the site's mark and name. TikTok gave
  its handle and address only (section 5). What the captures found and this lane fixed: captions
  held one line, not two (the limit left out the font's leading); a fallback card that leads
  with a handle did not name its site; Apple Music's live title uses no-break spaces, so the
  artist read "Rick Astley on Apple Music".
- Design round (Codex, one round, on the contact sheets): a profile's picture took the room of
  a post's (now a 64 pt square beside the words, `PostCard.isProfile`); a caption that only
  repeats the first line ("Ars Technica" twice) is left out. Not this lane's: Jump to Latest
  covers the corner of a card under it (the conversation's control).
- Privacy round (Codex, one round): fixed a duration overflow, a wait that was not bounded, a
  draft that could change during the send's wait, a redirect to another site keeping the first
  site's mark, a wall served at the post's own address, and the share extension's picture
  memory. Left as they were before this lane, for the lead: `og:image` may name any public
  host (and so can a DNS answer that changes); `importHandoff` reads the session's file on the
  main actor; Save for Later drops the shared picture.
