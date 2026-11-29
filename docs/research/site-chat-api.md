# Site chat: the wire contract (v1)

The app and the server are built in parallel against this file. Change it first, then the code.
Plan and reasons: `docs/research/site-chat.md`.

## Basics

- Base: `https://<CHAT_HOST>/v1`. `CHAT_HOST` is configuration on both sides (not chosen yet).
- JSON, UTF-8. Times are integers, milliseconds since 1970. Field names are camelCase.
- Unknown fields are ignored by both sides. A missing optional field equals `null`.
- Errors: an HTTP status and `{"error":{"code":"<code>"}}`. The app shows its own words for each
  code, never server text. Codes: `not_found`, `ineligible`, `blocked_site`, `removed`,
  `unauthorized`, `rate_limited` (with a `Retry-After` header, seconds), `too_long`, `held`,
  `bad_request`, `internal`.
- Statuses: 400 `bad_request` and `ineligible`, 401 `unauthorized`, 403 `blocked_site`, 404
  `not_found`, 405 `bad_request` (wrong method), 410 `removed`, 413 `too_long`, 426 `bad_request`
  (a live request without `Upgrade`), 429 `rate_limited`, 202 `held` (posted, waiting for review),
  500 `internal` (the app may retry once). Errors are never cached (`Cache-Control: no-store`).
- Read requests carry no credentials and no cookies. The server keeps no IP log for them.

## Keys (built by the app, checked by the server)

- `site`: the site key, lowercase ASCII (punycode): the registrable domain, e.g. `nytimes.com`,
  `alice.github.io`, `alice.substack.com`. Never a path: `github.com` is one site and a
  repository is a page of it. Server check: `^[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63}){1,10}$`, at most
  253 characters.
- `pathKey`: the page key, a path with an optional kept query, e.g. `/2026/11/29/story`,
  `/watch?v=abc`. A page on a subdomain of the site keeps its host: `//docs.example.com/intro`.
  The site thread's `pathKey` is the empty string. At most 2048 bytes. The server stores it as
  given and never parses it.
- `urlHash`: lowercase hex of `SHA-256(utf8(site + "\n" + pathKey))`.
  Vector: site `example.com`, pathKey `/a` → SHA-256 of the 14 bytes `example.com\n/a`.
- Thread `id`: 10 characters of `[0-9A-Za-z]`, random, made by the server.

## Objects

```
ThreadSummary { id, kind: "site"|"page", site, title: string?, displayUrl: string?,
                lastMessageAt: int, messageCount: int, posterCount: int }
Thread        = ThreadSummary + { state: "live"|"locked"|"removed", listed: bool, createdAt: int }
Author        { id: string, handle: string }
Message       { seq: int, author: Author?, body: string?, createdAt: int, replyTo: int?,
                deleted: bool, hidden: bool }
```

- `author` is null for a deleted account and for a deleted message. `body` is null when `deleted`
  is true.
- A `body` is 1 to 500 Unicode scalar values after trimming (Swift: `unicodeScalars.count`;
  JavaScript: `[...body].length`), so both sides count alike.
- `hidden` means reports put it behind a tap; `body` is still sent.
- `seq` starts at 1 and rises by one per thread, with no holes: a deleted or removed message
  keeps its row. A page of messages is therefore a run of adjacent `seq` values; anything else is
  a bad response. `replyTo` names a top-level message's `seq`, lower than the reply's own.
- `displayUrl` is null for a page whose address must not be published.

## Read

### `GET /v1/s/{site}`

What a tap on Chat sends. It names the site only.

```
200 { site, state: "open"|"blocked",
      siteThread: ThreadSummary?,
      threads: [ThreadSummary],          // listed page threads, newest activity first, at most 50
      pageHashes: [ { h: urlHash, id } ] // every page thread on the site that is not removed
    }                                    // (live or locked), listed or not; the 2000 with the
                                         // newest activity
```

- `Cache-Control: public, max-age=<n>` with `n` at most 60, counted from before the server's
  read. A site with nothing answers 200 with nulls and empty lists.
- `state: "blocked"` (the owner opted out, or a blocked category): everything else is empty.
  A block names one exact site key; it never spreads to other sites.
- The app hashes its own page key and looks it up in `pageHashes`. The server never gets the page.
- The app checks `site` against the grammar above before it sends anything, and checks that the
  answer names the same site and that every thread in it belongs to that site.

### `GET /v1/t/{id}?before=<seq>&limit=<n>`

```
200 { thread: Thread, messages: [Message], hasMore: bool, here: int }
```

- Without `before`: the newest `limit` messages (default and maximum 50), ascending by `seq`.
- With `before`: the `limit` messages just under that `seq`.
- `here` is the count of open live connections (0 until the count ships).
- A removed thread answers 410 `removed`. An unknown id answers 404 `not_found`.

### `GET /v1/t/{id}/live` (WebSocket)

Opened only while the thread is on screen. The app shows the thread from `GET /v1/t/{id}` first
and opens the socket beside it, so a refused or failed socket still leaves the thread readable.
The server replays nothing. The rule is subscribe,
then fetch: every time the socket connects, the app loads the newest page with `GET /v1/t/{id}`
and merges by `seq`; live frames that arrive meanwhile apply on top (a frame for a `seq` the app
already has replaces it). On a reconnect the app first drops every older page it had loaded and
keeps only what the newest page returns; older pages are loaded again when the user scrolls to
them. So nothing is missed in a gap, deletions and hidden changes included.
Frames are JSON text:

```
{ "type": "message", "message": Message }
{ "type": "deleted", "seq": int }
{ "type": "hidden",  "seq": int, "hidden": bool }
{ "type": "here",    "count": int }           // on connect and when the count changes
{ "type": "state",   "state": "live"|"locked"|"removed" }
{ "type": "resync" }                          // reserved: load the thread again
```

- Message frames for one thread arrive in rising `seq` order. After its reload, the app treats a
  `seq` more than one above the newest it has as a gap and loads the thread again.
- The app sends no JSON frames in v1, only protocol pings (every 30 s). A JSON or binary frame
  from the app closes the socket (policy violation, 1008).
- A thread takes at most 1,000 live connections and a site 10,000; past that the upgrade answers
  429 `rate_limited` with `Retry-After`, and the app shows the thread without live updates.
- After a `removed` state frame, or when the site is blocked, the server closes the socket. An
  upgrade for a removed thread answers 410, for a blocked site 403.
- On a drop the app reconnects: 1 s, 2 s, 5 s, 15 s, then every 30 s, and stops when the thread
  leaves the screen.

### `GET /t/{id}` (HTML, not under `/v1`)

The share link. A server-rendered, read-only page: site, page title, a link to the original page,
the messages, "Open in Plain" (`plainbrowser://t/<id>`), an App Store link. Open Graph tags hold
the site, the title and a count, never message text. A Smart App Banner carries
`app-argument=plainbrowser://t/<id>`.

## Write (phase 2; the shapes are fixed now so storage fits)

All need `Authorization: Bearer <session>`.

```
POST   /v1/threads              { kind, site, pathKey, urlHash, displayUrl?, title?, body, clientId }
                                → 200 { thread: Thread, message: Message }   // existing thread: joins it
POST   /v1/t/{id}/messages      { body, clientId, replyTo? } → 200 { message: Message }
DELETE /v1/t/{id}/messages/{seq}                             → 204
POST   /v1/t/{id}/reports       { seq?, reason }             → 204
PUT    /v1/blocks/{userId}  /  DELETE /v1/blocks/{userId}    → 204
```

- `clientId` is a UUID made by the app; a repeat returns the first result and posts nothing.
- `body`: 1 to 500 Unicode scalar values after trimming Unicode White_Space from both ends.
- Posts and moderation go through the site's room, which writes and then broadcasts in order.
- Auth, account, "your threads" and push endpoints are specified with phase 2.
